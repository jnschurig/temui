const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const cli = @import("../cli.zig");
const dirs = @import("../fs/dirs.zig");
const fs_path = @import("../fs/path.zig");
const reason = @import("../fs/reason.zig");
const ppm = @import("../ppm.zig");
const schema = @import("../config/schema.zig");
const map = @import("../controls/map.zig");
const host = @import("../libretro/host.zig");
const layout = @import("../saves/layout.zig");
const localtime = @import("../saves/localtime.zig");
const text = @import("../term/text.zig");
const client = @import("client.zig");
const ls = @import("ls.zig");
const proto = @import("proto.zig");
const registry = @import("registry.zig");
const rundir = @import("rundir.zig");
const sock = @import("sock.zig");
const frame_shm = @import("frame_shm.zig");
const Interrupt = @import("Interrupt.zig");

const timeout_s = 5;
const timeout: Io.Duration = .fromSeconds(timeout_s);

pub const Sub = enum {
    info,
    pause,
    @"resume",
    step,
    speed,
    input,
    @"save-state",
    @"load-state",
    @"list-states",
    @"delete-state",
    reset,
    @"export-sram",
    @"import-sram",
    memory,
    @"read-ram",
    @"write-ram",
    @"watch-ram",
    @"grab-frame",
    kill,
    raw,
};

pub const Ctl = struct {
    instance: []const u8 = "",
    action: Action = .raw,
    json: bool = false,
};

pub const Action = union(enum) {
    ask: proto.Args,
    write_ram: struct { space: []const u8, addr: u64, hex: []const u8 },
    grab_frame: struct { out: []const u8, transport: proto.Transport },
    watch_ram: Watched,
    export_sram: struct { file: []const u8, replace: bool },
    import_sram: struct { file: []const u8 },
    raw,
};

pub const Watched = struct {
    buf: [proto.max_watch_reads]proto.WatchRead = @splat(.{ .space = "", .addr = 0, .len = 0 }),
    len: usize = 0,
    on_change: bool = false,

    fn args(w: *const Watched) proto.WatchRam {
        return .{ .reads = w.buf[0..w.len], .on_change = w.on_change };
    }
};

pub const Parsed = struct {
    ctl: Ctl = .{},
    help: bool = false,
    verbose: bool = false,
    log_file: ?[]const u8 = null,
};

pub const Result = union(enum) { ok: Parsed, err: cli.Error };

const kept_states = "1-9, quick or a state name";
const states = "1-9, quick, a state name or an absolute path";
const button_names = text.joinList(@typeInfo(map.Button).@"enum".field_names, " or ");

const Fail = error{Usage};

pub fn parse(args: []const [:0]const u8) Result {
    var p: Parser = .{ .args = args };
    p.parse() catch return .{ .err = p.err };
    return .{ .ok = p.out };
}

const Parser = struct {
    args: []const [:0]const u8,
    i: usize = 0,
    out: Parsed = .{},
    err: cli.Error = undefined,
    buttons: proto.Buttons = .{},
    released: bool = false,
    given: usize = 0,
    pos: [3][]const u8 = undefined,
    watched: Watched = .{},
    watched_bytes: u64 = 0,
    force: bool = false,
    in_reply: bool = false,
    out_path: ?[]const u8 = null,
    port: u32 = 0,
    frame: ?u64 = null,

    fn fail(p: *Parser, e: cli.Error) Fail {
        p.err = e;
        return error.Usage;
    }

    fn parse(p: *Parser) Fail!void {
        var instance: ?[]const u8 = null;
        var sub: ?Sub = null;
        while (p.i < p.args.len) {
            const arg: []const u8 = p.args[p.i];
            p.i += 1;
            if (arg.len > 1 and arg[0] == '-') {
                try p.option(arg, sub);
            } else if (instance == null) {
                instance = arg;
            } else if (sub == null) {
                sub = std.meta.stringToEnum(Sub, arg) orelse
                    return p.fail(.{ .kind = .invalid_subcommand, .arg = "ctl", .value = arg });
            } else try p.positional(sub.?, arg);
        }
        if (p.out.help) return;
        p.out.ctl.instance = instance orelse return p.missing("<instance>", "ctl");
        p.out.ctl.action = try p.action(sub orelse return p.fail(.{ .kind = .invalid_subcommand, .arg = "ctl" }));
    }

    fn option(p: *Parser, arg: []const u8, sub: ?Sub) Fail!void {
        const eq = std.mem.findScalar(u8, arg, '=');
        const name = arg[0 .. eq orelse arg.len];
        if (eq == null) {
            if (eql(name, "-h") or eql(name, "--help")) {
                p.out.help = true;
                return;
            }
            if (eql(name, "-v") or eql(name, "--verbose")) {
                p.out.verbose = true;
                return;
            }
            if (eql(name, "--json") and sub != .raw) {
                p.out.ctl.json = true;
                return;
            }
            if (eql(name, "--force") and (sub == .kill or sub == .@"export-sram")) {
                p.force = true;
                return;
            }
            if (eql(name, "--on-change") and sub == .@"watch-ram") {
                p.watched.on_change = true;
                return;
            }
            if (eql(name, "--inline") and sub == .@"grab-frame") {
                p.in_reply = true;
                return;
            }
        }
        if (eql(name, "--log-file")) {
            p.out.log_file = try p.value(arg, eq);
        } else if (eql(name, "--out") and sub == .@"grab-frame") {
            p.out_path = try p.value(arg, eq);
        } else if (eql(name, "--port") and sub == .input) {
            const v = try p.value(arg, eq);
            const n = number(v);
            if (n == null or n.? >= host.max_ports)
                return p.bad(name, v, std.fmt.comptimePrint("0 to {d}", .{host.max_ports - 1}));
            p.port = @intCast(n.?);
        } else if (eql(name, "--frame") and sub == .input) {
            const v = try p.value(arg, eq);
            p.frame = number(v) orelse return p.bad(name, v, "a frame number");
        } else return p.fail(.{ .kind = .unknown_option, .arg = arg });
    }

    fn value(p: *Parser, arg: []const u8, eq: ?usize) Fail![]const u8 {
        const v: []const u8 = if (eq) |e| arg[e + 1 ..] else if (p.i < p.args.len) v: {
            p.i += 1;
            break :v p.args[p.i - 1];
        } else "";
        if (v.len == 0) return p.fail(.{ .kind = .missing_value, .arg = arg[0 .. eq orelse arg.len] });
        return v;
    }

    fn positional(p: *Parser, sub: Sub, arg: []const u8) Fail!void {
        const most: usize = switch (sub) {
            .info, .pause, .@"resume", .@"list-states", .reset, .memory, .@"grab-frame", .kill, .raw => 0,
            .step, .speed, .@"save-state", .@"load-state", .@"delete-state", .@"export-sram", .@"import-sram" => 1,
            .@"read-ram", .@"write-ram" => 3,
            .@"watch-ram" => return p.watch(arg),
            .input => {
                p.given += 1;
                var it = std.mem.tokenizeScalar(u8, arg, ',');
                while (it.next()) |b| {
                    if (eql(b, "none")) {
                        p.released = true;
                        continue;
                    }
                    const button = std.meta.stringToEnum(map.Button, b) orelse
                        return p.bad("<button>", b, comptime button_names ++ ", or none alone");
                    p.buttons.down[@backingInt(button)] = true;
                }
                return;
            },
        };
        if (p.given == most) return p.fail(.{ .kind = .unexpected_argument, .arg = arg });
        p.pos[p.given] = arg;
        p.given += 1;
    }

    fn watch(p: *Parser, arg: []const u8) Fail!void {
        const w = &p.watched;
        switch (p.given % place_names.len) {
            0 => {
                if (w.len == w.buf.len) return p.bad("<space>", arg, std.fmt.comptimePrint("in one of at most {d} places", .{proto.max_watch_reads}));
                w.buf[w.len].space = arg;
                w.len += 1;
            },
            1 => w.buf[w.len - 1].addr = try p.address(arg),
            2 => {
                const len = number(arg) orelse 0;
                if (len < 1 or len > proto.max_watch_bytes) return p.bad("<length>", arg, std.fmt.comptimePrint("1 to {d}", .{proto.max_watch_bytes}));
                p.watched_bytes += len;
                if (p.watched_bytes > proto.max_watch_bytes) return p.bad("<length>", arg, std.fmt.comptimePrint("at most {d} in all places together", .{proto.max_watch_bytes}));
                w.buf[w.len - 1].len = len;
            },
            else => unreachable,
        }
        p.given += 1;
    }

    fn action(p: *Parser, sub: Sub) Fail!Action {
        switch (sub) {
            .info => return .{ .ask = .{ .info = .{} } },
            .pause => return .{ .ask = .{ .pause = .{} } },
            .@"resume" => return .{ .ask = .{ .@"resume" = .{} } },
            .@"list-states" => return .{ .ask = .{ .list_states = .{} } },
            .reset => return .{ .ask = .{ .reset = .{} } },
            .memory => return .{ .ask = .{ .memory = .{} } },
            .kill => return .{ .ask = .{ .kill = .{ .force = p.force } } },
            .raw => return if (p.out.ctl.json) p.fail(.{ .kind = .unknown_option, .arg = "--json" }) else .raw,
            .step => {
                if (p.given == 0) return p.missing("<n>", "ctl step");
                const n = number(p.pos[0]) orelse 0;
                if (n < 1 or n > proto.max_step) return p.bad("<n>", p.pos[0], std.fmt.comptimePrint("1 to {d}", .{proto.max_step}));
                return .{ .ask = .{ .step = .{ .n = @intCast(n) } } };
            },
            .speed => {
                if (p.given == 0) return p.missing("<speed>", "ctl speed");
                const s = p.pos[0];
                if (std.meta.stringToEnum(proto.SpeedStep, s)) |step| return .{ .ask = .{ .set_speed = .{ .step = step } } };
                if (eql(s, "max")) return .{ .ask = .{ .set_speed = .{ .speed = .{ .value = .max } } } };
                const x = schema.positiveText(s) orelse return p.bad("<speed>", s, std.fmt.comptimePrint(
                    "a number from {d} to {d}, max, faster or slower",
                    .{ schema.min_number, schema.max_number },
                ));
                return .{ .ask = .{ .set_speed = .{ .speed = .{ .value = .{ .x = x } } } } };
            },
            .input => {
                const any = std.mem.findScalar(bool, &p.buttons.down, true) != null;
                if (!any and !p.released) return p.missing("<button>", "ctl input");
                if (any and p.released) return p.bad("<button>", "none", "alone, as it releases every button");
                return .{ .ask = .{ .set_input = .{ .port = p.port, .buttons = p.buttons, .frame = p.frame } } };
            },
            .@"save-state" => {
                if (p.given == 0) return p.missing("<state>", "ctl save-state");
                const r = stateRef(@FieldType(proto.Args, "save_state"), p.pos[0]) orelse return p.bad("<state>", p.pos[0], states);
                return .{ .ask = .{ .save_state = r } };
            },
            .@"load-state" => {
                if (p.given == 0) return p.missing("<state>", "ctl load-state");
                const r = stateRef(@FieldType(proto.Args, "load_state"), p.pos[0]) orelse return p.bad("<state>", p.pos[0], "resume, " ++ states);
                return .{ .ask = .{ .load_state = r } };
            },
            .@"delete-state" => {
                if (p.given == 0) return p.missing("<state>", "ctl delete-state");
                const r = stateRef(@FieldType(proto.Args, "delete_state"), p.pos[0]) orelse return p.bad("<state>", p.pos[0], kept_states);
                return .{ .ask = .{ .delete_state = r } };
            },
            .@"export-sram" => return .{ .export_sram = .{ .file = try p.file("ctl export-sram"), .replace = p.force } },
            .@"import-sram" => return .{ .import_sram = .{ .file = try p.file("ctl import-sram") } },
            .@"read-ram" => {
                const at = try p.place("ctl read-ram", "<length>");
                const len = number(p.pos[2]) orelse 0;
                if (len < 1 or len > proto.max_ram) return p.bad("<length>", p.pos[2], std.fmt.comptimePrint("1 to {d}", .{proto.max_ram}));
                return .{ .ask = .{ .read_ram = .{ .space = at.space, .addr = at.addr, .len = len } } };
            },
            .@"write-ram" => {
                const at = try p.place("ctl write-ram", "<hex>");
                const hex = p.pos[2];
                const digits = for (hex) |c| {
                    if (!std.ascii.isHex(c)) break false;
                } else true;
                if (!digits or hex.len == 0 or hex.len % 2 != 0) return p.bad("<hex>", hex, "bytes as pairs of hex digits, such as 00ff");
                if (hex.len / 2 > proto.max_ram) return p.bad("<hex>", "more", std.fmt.comptimePrint("at most {d} bytes", .{proto.max_ram}));
                return .{ .write_ram = .{ .space = at.space, .addr = at.addr, .hex = hex } };
            },
            .@"watch-ram" => {
                const n = p.given % place_names.len;
                if (p.given == 0 or n != 0) return p.missing(place_names[n], "ctl watch-ram");
                return .{ .watch_ram = p.watched };
            },
            .@"grab-frame" => return .{ .grab_frame = .{
                .out = p.out_path orelse return p.missing("--out", "ctl grab-frame"),
                .transport = if (p.in_reply) .@"inline" else .shm,
            } },
        }
    }

    const Place = struct { space: []const u8, addr: u64 };
    const place_names = [_][]const u8{ "<space>", "<address>", "<length>" };

    fn place(p: *Parser, comptime command: []const u8, comptime last: []const u8) Fail!Place {
        const names = [_][]const u8{ "<space>", "<address>", last };
        if (p.given < names.len) return p.missing(names[p.given], command);
        return .{ .space = p.pos[0], .addr = try p.address(p.pos[1]) };
    }

    fn address(p: *Parser, arg: []const u8) Fail!u64 {
        return number(arg) orelse p.bad("<address>", arg, "an offset or a bus address, such as 16 or 0x7E0000");
    }

    fn file(p: *Parser, command: []const u8) Fail![]const u8 {
        if (p.given == 0 or p.pos[0].len == 0) return p.missing("<file>", command);
        return p.pos[0];
    }

    fn missing(p: *Parser, what: []const u8, command: []const u8) Fail {
        return p.fail(.{ .kind = .missing_required, .arg = what, .value = command });
    }

    fn bad(p: *Parser, what: []const u8, v: []const u8, wants: []const u8) Fail {
        return p.fail(.{ .kind = .invalid_value, .arg = what, .value = v, .wants = wants });
    }
};

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn number(s: []const u8) ?u64 {
    if (s.len == 0 or !std.ascii.isDigit(s[0])) return null;
    return std.fmt.parseInt(u64, s, 0) catch null;
}

fn stateRef(T: type, s: []const u8) ?T {
    const r: T = switch (layout.StateArg.parse(s, builtin.os.tag) catch return null) {
        .path => |path| .{ .path = path },
        .which => |w| switch (w) {
            .slot => |n| .{ .slot = .{ .n = n } },
            .quick => .{ .slot = .{ .named = .quick } },
            .@"resume" => .{ .slot = .{ .named = .@"resume" } },
            .named => |n| .{ .name = n },
        },
    };
    return if (r.check() == null) r else null;
}

pub fn run(arena: Allocator, io: Io, env: dirs.Env, ctl: *const Ctl, stdout: *Io.Writer, stderr: *Io.Writer) !u8 {
    var r: Run = .{ .arena = arena, .io = io, .ctl = ctl, .stdout = stdout, .stderr = stderr };
    r.go(env) catch |err| switch (err) {
        error.Failed => return 1,
        else => |e| return e,
    };
    return 0;
}

const Run = struct {
    arena: Allocator,
    io: Io,
    ctl: *const Ctl,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
    meta: *const registry.Metadata = undefined,
    dir: Io.Dir = undefined,

    fn fail(r: *Run, comptime fmt: []const u8, args: anytype) (Io.Writer.Error || error{Failed}) {
        try r.stderr.print("temui: " ++ fmt ++ "\n", args);
        return error.Failed;
    }

    fn go(r: *Run, env: dirs.Env) !void {
        const dir = switch (try rundir.open(r.arena, r.io, env)) {
            .ok => |d| d,
            .err => |f| return r.fail("{f}", .{f}),
        };
        defer dir.dir.close(r.io);
        r.dir = dir.dir;
        const l = try registry.list(r.arena, r.io, dir.dir);
        r.meta = &(try r.find(l.entries)).meta;
        const what = Which{ .meta = r.meta };

        var c = client.Conn.open(r.arena, r.meta, timeout) catch |err| return switch (err) {
            error.WrongProtocol => r.fail("instance {f} (temui {f}) speaks protocol {d}; this temui speaks {d}", .{ what, text.escaped(r.meta.temui), r.meta.protocol, proto.version }),
            error.Busy => r.fail("instance {f} has as many clients as it takes", .{what}),
            else => r.lost(err),
        };
        if (r.ctl.action == .raw) return r.raw(&c);
        defer c.close();
        if (r.ctl.action == .grab_frame) return r.grabFrame(&c);
        if (r.ctl.action == .watch_ram) return r.watch(&c) catch |err| switch (err) {
            error.WriteFailed => {
                r.stdout.end = 0;
                return r.fail("can't write to stdout, so the watch has ended", .{});
            },
            else => |e| return e,
        };
        const args: proto.Args = switch (r.ctl.action) {
            .ask => |a| a,
            .write_ram => |w| .{
                .write_ram = .{
                    .space = w.space,
                    .addr = w.addr,
                    .data = .{
                        .bytes = bytes: {
                            const buf = try r.arena.alloc(u8, w.hex.len / 2);
                            break :bytes std.fmt.hexToBytes(buf, w.hex) catch unreachable;
                        },
                    },
                },
            },
            .export_sram => |x| .{ .export_sram = .{ .path = try r.absolute(x.file), .replace = x.replace } },
            .import_sram => |x| .{ .import_sram = .{ .path = try r.absolute(x.file) } },
            .grab_frame, .watch_ram, .raw => unreachable,
        };
        if (args == .step or args == .save_state or args == .export_sram) c.setTimeout(null) catch |err| return r.lost(err);
        const v = try r.ask(&c, args) orelse return;
        switch (args) {
            inline .info, .pause, .@"resume", .step, .set_speed, .set_input, .save_state, .load_state, .list_states, .delete_state, .reset, .export_sram, .import_sram, .memory, .read_ram, .write_ram, .kill => |a, t| {
                const result = proto.parseResult(t, r.arena, v) catch |err| return r.lost(err);
                try print(r.stdout, t, a, result);
            },
            .hello, .batch_ram, .watch_ram, .unwatch_ram, .grab_frame, .attach, .set_viewer_fps, .detach, .join, .leave, .set_mode, .hold, .panel => unreachable,
        }
    }

    fn absolute(r: *Run, file: []const u8) ![]const u8 {
        const cwd = std.process.currentPathAlloc(r.io, r.arena) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return r.fail("can't tell the current directory: {s}", .{reason.of(err)}),
        };
        return fs_path.join(r.arena, cwd, file, builtin.os.tag);
    }

    fn find(r: *Run, entries: []const registry.Entry) !*const registry.Entry {
        const ref = text.escaped(r.ctl.instance);
        switch (try registry.resolve(r.arena, entries, r.ctl.instance)) {
            .one => |e| return e,
            .many => |many| {
                try r.stderr.print("temui: '{f}' could be ", .{ref});
                for (many, 0..) |e, i| try r.stderr.print("{s}{f}", .{ if (i > 0) " or " else "", Which{ .meta = &e.meta } });
            },
            .none => {
                if (entries.len == 0) return r.fail("no instance '{f}': none are running", .{ref});
                try r.stderr.print("temui: no instance '{f}'; running: ", .{ref});
                for (entries, 0..) |*e, i| try r.stderr.print("{s}{f}", .{ if (i > 0) ", " else "", Which{ .meta = &e.meta } });
            },
        }
        try r.stderr.writeByte('\n');
        return error.Failed;
    }

    fn ask(r: *Run, c: *client.Conn, args: proto.Args) !?std.json.Value {
        return r.answer(c.request(r.arena, args) catch |err| return r.lost(err));
    }

    fn answer(r: *Run, reply: client.Conn.Reply) !?std.json.Value {
        if (r.ctl.json) {
            try r.stdout.print("{s}\n", .{reply.line});
            return if (reply.outcome == .ok) null else error.Failed;
        }
        switch (reply.outcome) {
            .ok => |v| return v,
            .failed => |f| return r.refused(f),
        }
    }

    fn refused(r: *Run, f: proto.Refusal) (Io.Writer.Error || error{Failed}) {
        const what = Which{ .meta = r.meta };
        if (f.known() == .in_use) if (f.viewers) |n|
            return r.fail("{d} other client{s} watching {f}; --force kills it anyway", .{ n, if (n == 1) " is" else "s are", what });
        if (f.known() == .exists) if (r.ctl.action == .export_sram)
            return r.fail("{f} exists already; --force replaces it", .{text.escaped(r.ctl.action.export_sram.file)});
        return r.fail("{f}: {f}", .{ what, text.escaped(if (f.message.len > 0) f.message else f.code) });
    }

    fn lost(r: *Run, err: anyerror) (Allocator.Error || Io.Writer.Error || error{Failed}) {
        const what = Which{ .meta = r.meta };
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Timeout => r.fail("instance {f} didn't answer within {d} s", .{ what, timeout_s }),
            error.Disconnected, error.ConnectionRefused, error.FileNotFound => r.fail("instance {f} has ended, or closed the connection", .{what}),
            error.BadMessage => r.fail("instance {f} sent something that isn't the protocol", .{what}),
            else => r.fail("can't reach instance {f}: {s}", .{ what, reason.of(err) }),
        };
    }

    fn grabFrame(r: *Run, c: *client.Conn) !void {
        const g = &r.ctl.action.grab_frame;
        var pixels: std.ArrayList(u8) = .empty;
        for (0..20) |_| {
            const reply = c.request(r.arena, .{ .grab_frame = .{ .transport = g.transport } }) catch |err| return r.lost(err);
            const v = switch (reply.outcome) {
                .ok => |v| v,
                .failed => |f| {
                    if (r.ctl.json) {
                        try r.stdout.print("{s}\n", .{reply.line});
                        return error.Failed;
                    }
                    if (f.known() == .unsupported and g.transport == .shm)
                        return r.fail("{f} has no shared memory for frames; use --inline", .{Which{ .meta = r.meta }});
                    return r.refused(f);
                },
            };
            const frame: host.Frame, const number_: u64 = switch (proto.parseResult(.grab_frame, r.arena, v) catch |err| return r.lost(err)) {
                .@"inline" => |f| .{ .{ .width = f.width, .height = f.height, .rgb = f.data.bytes }, f.frame },
                .shm => |f| shm: {
                    const got = r.readShm(&pixels, f) catch |err| switch (err) {
                        error.Torn => continue,
                        error.OutOfMemory => return error.OutOfMemory,
                        else => return r.fail("can't read the frame of {f} from shared memory: {s}; try --inline", .{ Which{ .meta = r.meta }, reason.of(err) }),
                    };
                    break :shm .{ got.image, got.number };
                },
            };
            if (frame.rgb.len != @as(u64, frame.width) * frame.height * 3) return r.lost(error.BadMessage);
            writePpm(r.io, g.out, frame) catch |err| return r.fail("can't write {f}: {s}", .{ text.escaped(g.out), reason.of(err) });
            if (r.ctl.json) {
                try r.stdout.print("{s}\n", .{reply.line});
            } else try r.stdout.print("frame {d}, {d}x{d}: {f}\n", .{ number_, frame.width, frame.height, text.escaped(g.out) });
            return;
        }
        return r.fail("other clients of {f} keep replacing the frame; try --inline", .{Which{ .meta = r.meta }});
    }

    fn readShm(r: *Run, pixels: *std.ArrayList(u8), f: proto.ShmFrame) !frame_shm.Reader.Frame {
        var reader: frame_shm.Reader = try .open(r.io, r.dir, &registry.nameOf(r.meta.id[0..registry.id_len].*, .frame));
        defer reader.close();
        return reader.read(r.arena, pixels, f.slot, f.seq);
    }

    fn watch(r: *Run, c: *client.Conn) !void {
        const interrupt = Interrupt.install();
        const reply = c.request(r.arena, .{ .watch_ram = r.ctl.action.watch_ram.args() }) catch |err| return r.lost(err);
        c.setTimeout(null) catch |err| return r.lost(err);
        if (!interrupt.begin()) return;
        if (try r.answer(reply)) |v| {
            const now = proto.parseResult(.watch_ram, r.arena, v) catch |err| return r.lost(err);
            try printWatched(r.stdout, .{ .frame = now.frame, .skipped = 0, .data = now.data });
        }
        try r.stdout.flush();
        if (!interrupt.end()) return;

        var each: std.heap.ArenaAllocator = .init(r.arena);
        while (c.line() catch |err| return r.lost(err)) |l| {
            _ = each.reset(.retain_capacity);
            const message = proto.parseMessage(each.allocator(), l) catch |err| return r.lost(err);
            if (!interrupt.begin()) return;
            if (r.ctl.json) try r.stdout.print("{s}\n", .{l});
            const ended = switch (message) {
                .event => |e| switch (e) {
                    .ram => |ram| ended: {
                        if (!r.ctl.json) try printWatched(r.stdout, ram);
                        break :ended false;
                    },
                    .exit => true,
                    .status => false,
                    .frame => false,
                },
                .reply, .unknown_event => false,
            };
            try r.stdout.flush();
            if (!interrupt.end() or ended) return;
        }
        return r.lost(error.Disconnected);
    }

    fn raw(r: *Run, c: *client.Conn) !void {
        c.setTimeout(null) catch |err| return r.lost(err);
        const lines = try r.arena.create(Lines);
        lines.* = .{ .io = r.io, .socket = c.socket };
        const thread = try std.Thread.spawn(.{}, Lines.send, .{lines});
        thread.detach();

        var each: std.heap.ArenaAllocator = .init(r.arena);
        var refusals = false;
        while (c.line() catch |err| return r.lost(err)) |l| {
            _ = each.reset(.retain_capacity);
            var is_reply = false;
            switch (proto.parseMessage(each.allocator(), l) catch |err| return r.lost(err)) {
                .event, .unknown_event => {},
                .reply => |reply| {
                    is_reply = true;
                    if (reply.id) |id| if (id.eql(.{ .string = Lines.end_id })) break;
                    if (reply.outcome == .failed) refusals = true;
                },
            }
            try r.stdout.print("{s}\n", .{l});
            try r.stdout.flush();
            if (is_reply and lines.answer()) break;
        } else {
            const left = lines.sent.load(.seq_cst) -| lines.answered.load(.seq_cst);
            if (left > 0) return r.fail("instance {f} closed the connection with {d} line{s} unanswered", .{ Which{ .meta = r.meta }, left, if (left == 1) "" else "s" });
        }
        if (lines.failed.load(.acquire)) return r.fail("can't read stdin", .{});
        if (refusals) return error.Failed;
    }
};

const Lines = struct {
    io: Io,
    socket: sock.Handle,
    sent: std.atomic.Value(u64) = .init(0),
    answered: std.atomic.Value(u64) = .init(0),
    ended: std.atomic.Value(bool) = .init(false),
    failed: std.atomic.Value(bool) = .init(false),

    const end_id = "temui ctl: end of input";
    const end_request = "{\"id\":\"" ++ end_id ++ "\",\"cmd\":\"info\"}\n";

    fn answer(l: *Lines) bool {
        const n = l.answered.fetchAdd(1, .seq_cst) + 1;
        return l.ended.load(.seq_cst) and n >= l.sent.load(.seq_cst);
    }

    fn send(l: *Lines) void {
        var buf: [64 * 1024]u8 = undefined;
        const stdin: Io.File = .stdin();
        var last: u8 = '\n';
        while (true) {
            const n = stdin.readStreaming(l.io, &.{&buf}) catch |err| switch (err) {
                error.EndOfStream => break,
                else => {
                    l.failed.store(true, .release);
                    break;
                },
            };
            if (n == 0) continue;
            _ = l.sent.fetchAdd(std.mem.countScalar(u8, buf[0..n], '\n'), .seq_cst);
            last = buf[n - 1];
            if (!l.write(buf[0..n])) return;
        }
        if (last != '\n') {
            _ = l.sent.fetchAdd(1, .seq_cst);
            if (!l.write("\n")) return;
        }
        l.ended.store(true, .seq_cst);
        if (l.answered.load(.seq_cst) >= l.sent.load(.seq_cst)) _ = l.write(end_request);
    }

    fn write(l: *Lines, bytes: []const u8) bool {
        var left = bytes;
        while (left.len > 0) switch (sock.write(l.socket, left)) {
            .n => |n| left = left[n..],
            .would_block => {},
            .closed => return false,
        };
        return true;
    }
};

const Which = struct {
    meta: *const registry.Metadata,

    pub fn format(w: Which, out: *Io.Writer) Io.Writer.Error!void {
        try out.writeAll(w.meta.id);
        if (w.meta.name) |n| try out.print(" ({f})", .{text.escaped(n)});
    }
};

fn writePpm(io: Io, path: []const u8, frame: host.Frame) !void {
    const file = try Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var w = file.writer(io, &buf);
    ppm.write(&w.interface, frame.width, frame.height, frame.rgb) catch return w.err.?;
    w.interface.flush() catch return w.err.?;
}

fn print(w: *Io.Writer, comptime cmd: proto.Command, args: @FieldType(proto.Args, @tagName(cmd)), v: @FieldType(proto.Result, @tagName(cmd))) !void {
    switch (cmd) {
        .info => try printInfo(w, &v),
        .pause => try w.print("paused at frame {d}\n", .{v.frame}),
        .@"resume" => try w.print("running from frame {d}\n", .{v.frame}),
        .step => try w.print("frame {d}\n", .{v.frame}),
        .set_speed => try w.print("speed {f}\n", .{ls.SpeedText{ .speed = v.speed.value }}),
        .set_input => try w.print("in effect from frame {d}\n", .{v.frame}),
        .save_state => try w.print("saved frame {d}: {f}\n", .{ v.frame, text.escaped(v.path) }),
        .load_state => try w.print("loaded at frame {d}: {f}\n", .{ v.frame, text.escaped(v.path) }),
        .list_states => {
            if (v.slots.len + v.named.len == 0) try w.writeAll("no saved states\n");
            for (v.slots) |s| {
                try printTime(w, s.time);
                switch (s.slot) {
                    .n => |n| try w.print("  {d}\n", .{n}),
                    .named => |n| try w.print("  {t}\n", .{n}),
                }
            }
            for (v.named) |n| {
                try printTime(w, n.time);
                try w.print("  {f}\n", .{text.escaped(n.name)});
            }
        },
        .delete_state => try w.print("deleted, and kept as .bak: {f}\n", .{text.escaped(v.path)}),
        .reset => try w.print("reset after frame {d}\n", .{v.frame}),
        .export_sram => try w.print("exported SRAM of frame {d}: {f}\n", .{ v.frame, text.escaped(v.path) }),
        .import_sram => {
            try w.print("imported SRAM and reset after frame {d}: {f}\n", .{ v.frame, text.escaped(v.path) });
            if (v.file_size != v.sram_size) try w.print("warning: the file has {d} bytes, but the game's SRAM {d}\n", .{ v.file_size, v.sram_size });
        },
        .memory => {
            if (v.spaces.len == 0) try w.writeAll("no memory spaces\n");
            for (v.spaces) |*s| try printSpace(w, s);
        },
        .read_ram => try hexDump(w, args.addr, v.data.bytes),
        .write_ram => try w.print("written after frame {d}\n", .{v.frame}),
        .kill => try w.print("killed at frame {d}\n", .{v.frame}),
        else => comptime unreachable,
    }
}

fn printTime(w: *Io.Writer, unix_s: ?i64) Io.Writer.Error!void {
    var buf: localtime.Buf = undefined;
    try w.writeAll(localtime.format(&buf, unix_s orelse -1));
}

fn printSpace(w: *Io.Writer, s: *const proto.SpaceInfo) Io.Writer.Error!void {
    try w.print("{f}  {d}", .{ text.escaped(s.space), s.size });
    if (s.read_only orelse false) try w.writeAll("  read-only");
    if (s.source) |source| try w.print("  {f} map", .{text.escaped(source)});
    try w.writeByte('\n');
    for (s.ranges orelse &.{}) |r| {
        try w.print("  0x{X:0>6}-0x{X:0>6}", .{ r.start, r.start +| (r.len -| 1) });
        try w.writeAll(if (r.read_only) "  read-only\n" else "\n");
    }
}

fn printInfo(w: *Io.Writer, i: *const proto.Info) Io.Writer.Error!void {
    try w.print("id       {s}\n", .{i.id});
    if (i.name) |n| try w.print("name     {f}\n", .{text.escaped(n)});
    try w.print("pid      {d}\n", .{i.pid});
    try w.print("kind     {f}\n", .{ls.KindText{ .kind = i.kind, .playable = i.playable, .detached = i.detached }});
    try w.print("rom      {f}\n", .{text.escaped(i.rom)});
    try w.print("core     {f}\n", .{text.escaped(i.core)});
    if (i.system) |s| try w.print("system   {f}\n", .{text.escaped(s)});
    try w.print("state    {s}\n", .{ls.stateText(i)});
    try w.print("frame    {f}\n", .{ls.Progress{ .info = i }});
    try w.print("speed    {f}\n", .{ls.SpeedText{ .speed = i.speed.value }});
    try w.print("fps      {d:.1}\n", .{i.fps});
    try w.print("uptime   {f}\n", .{ls.Uptime{ .seconds = i.uptime }});
    try w.print("viewers  {d}\n", .{i.viewers});
    if (i.persist) |p| {
        try w.print("saves    {f}\n", .{text.escaped(p)});
    } else try w.writeAll("saves    nowhere (no --persist)\n");
    try w.writeAll("memory  ");
    for (i.spaces) |s| try w.print(" {f}", .{text.escaped(s.space)});
    try w.writeAll(if (i.spaces.len == 0) " none\n" else "\n");
    try w.writeAll("frames  ");
    for (i.transports) |t| try w.print(" {f}", .{text.escaped(t)});
    try w.writeByte('\n');
}

fn printWatched(w: *Io.Writer, ram: proto.Ram) Io.Writer.Error!void {
    try w.print("{d}", .{ram.frame});
    for (ram.data) |d| {
        if (d) |b| try w.print("  {x}", .{b.bytes}) else try w.writeAll("  -");
    }
    if (ram.skipped > 0) try w.print("  ({d} skipped)", .{ram.skipped});
    try w.writeByte('\n');
}

fn hexDump(w: *Io.Writer, addr: u64, bytes: []const u8) Io.Writer.Error!void {
    var i: usize = 0;
    while (i < bytes.len) : (i += 16) {
        const row = bytes[i..@min(i + 16, bytes.len)];
        try w.print("{x:0>8} ", .{addr + i});
        for (0..16) |n| {
            if (n == 8) try w.writeByte(' ');
            if (n < row.len) try w.print(" {x:0>2}", .{row[n]}) else try w.writeAll("   ");
        }
        try w.writeAll("  |");
        for (row) |b| try w.writeByte(if (std.ascii.isPrint(b)) b else '.');
        try w.writeAll("|\n");
    }
}

const testing = std.testing;
const test_options = @import("test_options");
const testcore = @import("testcore_spec");
const rep = @import("../testing/strings.zig").rep;
const wait = @import("../testing/wait.zig");
const Instances = @import("../testing/Instances.zig");
const Remote = @import("../testing/ControlClient.zig");

const abs_state = if (builtin.os.tag == .windows) "C:\\s\\a.state" else "/s/a.state";

fn expectAction(args: []const [:0]const u8, want: Action) !void {
    const p = switch (parse(args)) {
        .ok => |p| p,
        .err => |e| {
            var buf: [512]u8 = undefined;
            var w: Io.Writer = .fixed(&buf);
            e.write(&w) catch {};
            std.debug.print("{s}\n", .{w.buffered()});
            return error.TestUnexpectedResult;
        },
    };
    try testing.expectEqualStrings("bot", p.ctl.instance);
    try testing.expectEqualDeep(want, p.ctl.action);
}

test "parse: every command" {
    try expectAction(&.{ "bot", "info" }, .{ .ask = .{ .info = .{} } });
    try expectAction(&.{ "bot", "pause" }, .{ .ask = .{ .pause = .{} } });
    try expectAction(&.{ "bot", "resume" }, .{ .ask = .{ .@"resume" = .{} } });
    try expectAction(&.{ "bot", "memory" }, .{ .ask = .{ .memory = .{} } });
    try expectAction(&.{ "bot", "step", "60" }, .{ .ask = .{ .step = .{ .n = 60 } } });
    try expectAction(&.{ "bot", "speed", "0.5" }, .{ .ask = .{ .set_speed = .{ .speed = .{ .value = .{ .x = 0.5 } } } } });
    try expectAction(&.{ "bot", "speed", "max" }, .{ .ask = .{ .set_speed = .{ .speed = .{ .value = .max } } } });
    try expectAction(&.{ "bot", "speed", "slower" }, .{ .ask = .{ .set_speed = .{ .step = .slower } } });
    try expectAction(&.{ "bot", "input", "a,up", "start", "--port", "1", "--frame=70" }, .{ .ask = .{ .set_input = .{ .port = 1, .buttons = .of(&.{ .a, .up, .start }), .frame = 70 } } });
    try expectAction(&.{ "bot", "input", "none" }, .{ .ask = .{ .set_input = .{ .port = 0, .buttons = .{} } } });
    try expectAction(&.{ "bot", "save-state", "3" }, .{ .ask = .{ .save_state = .{ .slot = .{ .n = 3 } } } });
    try expectAction(&.{ "bot", "save-state", "quick" }, .{ .ask = .{ .save_state = .{ .slot = .{ .named = .quick } } } });
    try expectAction(&.{ "bot", "save-state", "before boss" }, .{ .ask = .{ .save_state = .{ .name = "before boss" } } });
    try expectAction(&.{ "bot", "load-state", "resume" }, .{ .ask = .{ .load_state = .{ .slot = .{ .named = .@"resume" } } } });
    try expectAction(&.{ "bot", "load-state", abs_state }, .{ .ask = .{ .load_state = .{ .path = abs_state } } });
    try expectAction(&.{ "bot", "list-states" }, .{ .ask = .{ .list_states = .{} } });
    try expectAction(&.{ "bot", "delete-state", "quick" }, .{ .ask = .{ .delete_state = .{ .slot = .{ .named = .quick } } } });
    try expectAction(&.{ "bot", "delete-state", "boss" }, .{ .ask = .{ .delete_state = .{ .name = "boss" } } });
    try expectAction(&.{ "bot", "reset" }, .{ .ask = .{ .reset = .{} } });
    try expectAction(&.{ "bot", "export-sram", "a.srm" }, .{ .export_sram = .{ .file = "a.srm", .replace = false } });
    try expectAction(&.{ "bot", "export-sram", "--force", "a.srm" }, .{ .export_sram = .{ .file = "a.srm", .replace = true } });
    try expectAction(&.{ "bot", "import-sram", "a.srm" }, .{ .import_sram = .{ .file = "a.srm" } });
    try expectAction(&.{ "bot", "read-ram", "system_ram", "0x10", "16" }, .{ .ask = .{ .read_ram = .{ .space = "system_ram", .addr = 16, .len = 16 } } });
    try expectAction(&.{ "bot", "write-ram", "save_ram", "8", "00fF" }, .{ .write_ram = .{ .space = "save_ram", .addr = 8, .hex = "00fF" } });
    var watched: Watched = .{ .len = 2, .on_change = true };
    watched.buf[0] = .{ .space = "bus", .addr = 0x7E0000, .len = 2 };
    watched.buf[1] = .{ .space = "rtc", .addr = 8, .len = 1 };
    try expectAction(&.{ "bot", "watch-ram", "bus", "0x7E0000", "2", "--on-change", "rtc", "8", "1" }, .{ .watch_ram = watched });
    try expectAction(&.{ "bot", "grab-frame", "--out", "f.ppm" }, .{ .grab_frame = .{ .out = "f.ppm", .transport = .shm } });
    try expectAction(&.{ "bot", "grab-frame", "--inline", "--out=f.ppm" }, .{ .grab_frame = .{ .out = "f.ppm", .transport = .@"inline" } });
    try expectAction(&.{ "bot", "kill" }, .{ .ask = .{ .kill = .{} } });
    try expectAction(&.{ "bot", "kill", "--force" }, .{ .ask = .{ .kill = .{ .force = true } } });
    try expectAction(&.{ "bot", "raw" }, .raw);
}

test "parse: options of every command" {
    const p = parse(&.{ "-v", "bot", "--json", "info", "--log-file", "l" }).ok;
    try testing.expect(p.ctl.json and p.verbose and !p.help);
    try testing.expectEqualStrings("l", p.log_file.?);
    try testing.expect(parse(&.{"--help"}).ok.help);
    try testing.expect(parse(&.{ "bot", "step", "-h" }).ok.help);
}

fn tooManyPlaces() []const [:0]const u8 {
    var args: []const [:0]const u8 = &.{ "bot", "watch-ram" };
    for (0..proto.max_watch_reads) |_| args = args ++ &[_][:0]const u8{ "rtc", "0", "1" };
    return args ++ &[_][:0]const u8{"bus"};
}

test "parse: usage errors" {
    const Case = struct { []const [:0]const u8, []const u8 };
    for ([_]Case{
        .{ &.{}, "ctl requires '<instance>'" },
        .{ &.{"bot"}, "ctl needs one of info, pause, " },
        .{ &.{ "bot", "hop" }, "unknown ctl command 'hop'; expected info, pause, " },
        .{ &.{ "bot", "info", "x" }, "unexpected argument 'x'" },
        .{ &.{ "bot", "step", "1", "2" }, "unexpected argument '2'" },
        .{ &.{ "bot", "pause", "--force" }, "unknown option '--force'" },
        .{ &.{ "bot", "kill", "--force=1" }, "unknown option '--force=1'" },
        .{ &.{ "bot", "info", "--inline" }, "unknown option '--inline'" },
        .{ &.{ "bot", "raw", "--json" }, "unknown option '--json'" },
        .{ &.{ "bot", "--json", "raw" }, "unknown option '--json'" },
        .{ &.{ "bot", "step" }, "ctl step requires '<n>'" },
        .{ &.{ "bot", "step", "0" }, "<n> must be 1 to 1000000; got '0'" },
        .{ &.{ "bot", "step", "1000001" }, "<n> must be 1 to 1000000; got '1000001'" },
        .{ &.{ "bot", "speed" }, "ctl speed requires '<speed>'" },
        .{ &.{ "bot", "speed", "0" }, "<speed> must be a number from " },
        .{ &.{ "bot", "input" }, "ctl input requires '<button>'" },
        .{ &.{ "bot", "input", "a", "q" }, "<button> must be b, y, select, " },
        .{ &.{ "bot", "input", "a", "none" }, "<button> must be alone, as it releases every button; got 'none'" },
        .{ &.{ "bot", "input", "a", "--port", "99" }, "--port must be 0 to " },
        .{ &.{ "bot", "input", "a", "--frame", "x" }, "--frame must be a frame number; got 'x'" },
        .{ &.{ "bot", "input", "a", "--frame" }, "option '--frame' requires a value" },
        .{ &.{ "bot", "save-state", "a/b" }, "<state> must be 1-9, quick, " },
        .{ &.{ "bot", "save-state", "resume" }, "<state> must be 1-9, quick, " },
        .{ &.{ "bot", "load-state" }, "ctl load-state requires '<state>'" },
        .{ &.{ "bot", "delete-state" }, "ctl delete-state requires '<state>'" },
        .{ &.{ "bot", "delete-state", "resume" }, "<state> must be 1-9, quick or a state name; got 'resume'" },
        .{ &.{ "bot", "delete-state", abs_state }, "<state> must be 1-9, quick or a state name; got '" },
        .{ &.{ "bot", "reset", "1" }, "unexpected argument '1'" },
        .{ &.{ "bot", "export-sram" }, "ctl export-sram requires '<file>'" },
        .{ &.{ "bot", "import-sram", "--force", "a" }, "unknown option '--force'" },
        .{ &.{ "bot", "import-sram", "" }, "ctl import-sram requires '<file>'" },
        .{ &.{ "bot", "read-ram", "rtc" }, "ctl read-ram requires '<address>'" },
        .{ &.{ "bot", "read-ram", "rtc", "x", "1" }, "<address> must be an offset or a bus address, " },
        .{ &.{ "bot", "read-ram", "rtc", "0", "1048577" }, "<length> must be 1 to 1048576; got '1048577'" },
        .{ &.{ "bot", "write-ram", "rtc", "0" }, "ctl write-ram requires '<hex>'" },
        .{ &.{ "bot", "write-ram", "rtc", "0", "abc" }, "<hex> must be bytes as pairs of hex digits, " },
        .{ &.{ "bot", "write-ram", "rtc", "0", "0x" }, "<hex> must be bytes as pairs of hex digits, " },
        .{ &.{ "bot", "read-ram", "rtc", "0", "1", "--on-change" }, "unknown option '--on-change'" },
        .{ &.{ "bot", "watch-ram" }, "ctl watch-ram requires '<space>'" },
        .{ &.{ "bot", "watch-ram", "rtc" }, "ctl watch-ram requires '<address>'" },
        .{ &.{ "bot", "watch-ram", "rtc", "0", "1", "bus", "0" }, "ctl watch-ram requires '<length>'" },
        .{ &.{ "bot", "watch-ram", "rtc", "x", "1" }, "<address> must be an offset or a bus address, " },
        .{ &.{ "bot", "watch-ram", "rtc", "0", "0" }, "<length> must be 1 to 65536; got '0'" },
        .{ &.{ "bot", "watch-ram", "rtc", "0", "65536", "rtc", "0", "1" }, "<length> must be at most 65536 in all places together; got '1'" },
        .{ comptime tooManyPlaces(), "<space> must be in one of at most 256 places; got 'bus'" },
        .{ &.{ "bot", "grab-frame" }, "ctl grab-frame requires '--out'" },
    }) |c| {
        var buf: [1024]u8 = undefined;
        var w: Io.Writer = .fixed(&buf);
        const r = parse(c[0]);
        if (r == .ok) std.debug.print("parsed, instead of: {s}\n", .{c[1]});
        try testing.expect(r == .err);
        try r.err.write(&w);
        try testing.expectStringStartsWith(w.buffered(), "temui: ");
        try testing.expectStringStartsWith(w.buffered()["temui: ".len..], c[1]);
    }
}

test "hex dump: full and partial lines" {
    var buf: [512]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try hexDump(&w, 0x10, "0123456789abcdef\x00\xffA");
    try testing.expectEqualStrings("00000010  30 31 32 33 34 35 36 37  38 39 61 62 63 64 65 66  |0123456789abcdef|\n" ++
        "00000020  00 ff 41 " ++ comptime rep("   ", 13) ++ "  |..A|\n", w.buffered());
}

test "memory spaces: size, kind and ranges" {
    var buf: [512]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    for (&[_]proto.SpaceInfo{
        .{ .space = "system_ram", .size = 2048 },
        .{ .space = "rom", .size = 16, .read_only = true },
        .{ .space = "bus", .size = 0x1000000, .source = "core", .ranges = &.{
            .{ .start = 0, .len = 0x2000, .read_only = false },
            .{ .start = 0xFFFFFF, .len = 1, .read_only = true },
            .{ .start = 0x80000000, .len = 0x10, .read_only = false },
        } },
    }) |*s| try printSpace(&w, s);
    try testing.expectEqualStrings(
        \\system_ram  2048
        \\rom  16  read-only
        \\bus  16777216  core map
        \\  0x000000-0x001FFF
        \\  0xFFFFFF-0xFFFFFF  read-only
        \\  0x80000000-0x8000000F
        \\
    , w.buffered());
}

test "watched memory: values, unreadable places and skipped events" {
    var buf: [128]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try printWatched(&w, .{ .frame = 7, .skipped = 0, .data = &.{ .{ .bytes = "\x00\xff" }, null, .{ .bytes = "A" } } });
    try printWatched(&w, .{ .frame = 90, .skipped = 82, .data = &.{null} });
    try testing.expectEqualStrings("7  00ff  -  41\n90  -  (82 skipped)\n", w.buffered());
}

fn spawnBot(in: *const Instances, extra: []const []const u8) !void {
    const args = try std.mem.concat(testing.allocator, []const u8, &.{
        &.{ "ctl", "spawn", "--rom", test_options.testcore_rom, "--paused", "--name", "bot" }, extra,
    });
    defer testing.allocator.free(args);
    const r = try in.run(args);
    defer r.deinit();
    try testing.expectEqualStrings("", r.stderr);
    try testing.expectEqual(registry.id_len + 1, r.stdout.len);
}

test "ctl and ls: drive a run from the command line" {
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    try in.expectRun(&.{ "ctl", "bot", "info" }, 1, "", "temui: no instance 'bot': none are running\n");
    try in.expectRun(&.{ "ls", "--json" }, 0, "[]\n", "");
    try spawnBot(&in, &.{});

    try in.expectRun(&.{ "ctl", "bot", "step", "5" }, 0, "frame 5\n", "");
    try in.expectRun(&.{ "ctl", "bot", "speed", "2" }, 0, "speed 2x\n", "");
    try in.expectRun(&.{ "ctl", "bot", "speed", "slower" }, 0, "speed 1x\n", "");
    try in.expectRun(&.{ "ctl", "bot", "input", "a", "--frame", "9" }, 0, "in effect from frame 9\n", "");
    try in.expectRun(&.{ "ctl", "bot", "input", "a", "--frame", "5" }, 1, "", "): frame 5 isn't ahead: the last frame run is 5\n");
    {
        const r = try in.run(&.{ "ctl", "bot", "memory" });
        defer r.deinit();
        try testing.expectStringStartsWith(r.stdout, "save_ram  8192\nsystem_ram  2048\nrom  ");
        try testing.expectStringEndsWith(r.stdout, "  read-only\n");
    }
    try in.expectRun(&.{ "ctl", "bot", "write-ram", "system_ram", "0x10", "00ff41" }, 0, "written after frame 5\n", "");
    try in.expectRun(&.{ "ctl", "bot", "read-ram", "system_ram", "17", "2" }, 0, "00000011  ff 41 " ++ comptime rep("   ", 14) ++ "  |.A|\n", "");
    try in.expectRun(&.{ "ctl", "bot", "save-state", "1" }, 1, "", "no save directory");
    try in.expectRun(&.{ "ctl", "bot", "pause", "--json" }, 0, "{\"id\":2,\"ok\":true,\"result\":{\"frame\":5}}\n", "");
    try in.expectRun(&.{ "ctl", "bot", "read-ram", "bus", "0", "1", "--json" }, 1, "{\"id\":2,\"ok\":false,\"error\":{\"code\":\"unsupported\",\"message\":\"there is no memory space 'bus' here\"}}\n", "");
    try in.expectRun(&.{ "ctl", "bot", "step" }, 2, "", "temui: ctl step requires '<n>'\n");

    var entries = try in.list();
    defer entries.deinit();
    const id = &entries.entries[0].id;
    {
        const r = try in.run(&.{ "ctl", id, "info" });
        defer r.deinit();
        try testing.expectStringStartsWith(r.stdout, "id       ");
        for ([_][]const u8{ "\nname     bot\n", "\nkind     run (detached)\n", "\nstate    paused\n", "\nframe    5\n", "\nviewers  0\n", "\nmemory   save_ram system_ram rom\n", "\nframes   shm inline\n" }) |part|
            try testing.expect(std.mem.find(u8, r.stdout, part) != null);
    }
    const running = try testing.allocator.print("temui: no instance 'zz9'; running: {s} (bot)\n", .{id});
    defer testing.allocator.free(running);
    try in.expectRun(&.{ "ctl", "zz9", "info" }, 1, "", running);
    {
        const r = try in.run(&.{ "ctl", "list" });
        defer r.deinit();
        try testing.expectStringStartsWith(r.stdout, "id      name  pid ");
        try testing.expect(std.mem.find(u8, r.stdout, id) != null);
    }

    var viewer: Remote = try .remote(entries.entries[0].meta.socket);
    defer viewer.close();
    try viewer.send("{\"id\":1,\"cmd\":\"attach\",\"fps\":1}\n");
    try viewer.expect("\"viewers\":1");
    try in.expectRun(&.{ "ctl", "bot", "kill" }, 1, "", "temui: 1 other client is watching ");
    try in.expectRun(&.{ "ctl", "bot", "kill", "--force" }, 0, "killed at frame 5\n", "");
    try viewer.expectLast("\"kill\"");
    try in.expectNone();
}

test "ctl: states, reset, and SRAM out and in" {
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const root = Io.Dir.path.dirname(in.path).?;
    const saves = try Io.Dir.path.join(testing.allocator, &.{ root, "saves" });
    defer testing.allocator.free(saves);
    const file = try Io.Dir.path.join(testing.allocator, &.{ root, "x.srm" });
    defer testing.allocator.free(file);
    try spawnBot(&in, &.{ "--persist", saves });
    try in.expectRun(&.{ "ctl", "bot", "list-states" }, 0, "no saved states\n", "");
    try in.expectRun(&.{ "ctl", "bot", "step", "5" }, 0, "frame 5\n", "");
    for ([_][]const u8{ "3", "boss" }) |state| {
        const r = try in.run(&.{ "ctl", "bot", "save-state", state });
        defer r.deinit();
        try testing.expectStringStartsWith(r.stdout, "saved frame 5: ");
    }
    {
        const r = try in.run(&.{ "ctl", "bot", "list-states" });
        defer r.deinit();
        try testing.expect(std.mem.find(u8, r.stdout, "  3\n") != null);
        try testing.expectStringEndsWith(r.stdout, "  boss\n");
        const deleted = try in.run(&.{ "ctl", "bot", "delete-state", "boss" });
        defer deleted.deinit();
        try testing.expectStringStartsWith(deleted.stdout, "deleted, and kept as .bak: ");
    }
    try in.expectRun(&.{ "ctl", "bot", "delete-state", "boss" }, 1, "", "boss.state: there is no such file\n");

    const exported = try testing.allocator.print("exported SRAM of frame 5: {s}\n", .{file});
    defer testing.allocator.free(exported);
    const imported = try testing.allocator.print("imported SRAM and reset after frame 7: {s}\n", .{file});
    defer testing.allocator.free(imported);
    try in.expectRun(&.{ "ctl", "bot", "export-sram", file }, 0, exported, "");
    try in.expectRun(&.{ "ctl", "bot", "export-sram", file }, 1, "", "x.srm exists already; --force replaces it\n");
    try in.expectRun(&.{ "ctl", "bot", "export-sram", file, "--force" }, 0, exported, "");
    try in.expectRun(&.{ "ctl", "bot", "step", "2" }, 0, "frame 7\n", "");
    try in.expectRun(&.{ "ctl", "bot", "import-sram", file }, 0, imported, "");
    try in.expectRun(&.{ "ctl", "bot", "read-ram", "save_ram", "0", "4" }, 0, "00000000  05 00 00 00 " ++ comptime rep("   ", 12) ++ "  |....|\n", "");
    try in.expectRun(&.{ "ctl", "bot", "reset" }, 0, "reset after frame 7\n", "");
}

test "ctl: the bus, through the core's map" {
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    try spawnBot(&in, &.{ "--option", testcore.memory_map_key ++ "=on" });
    {
        const r = try in.run(&.{ "ctl", "bot", "memory" });
        defer r.deinit();
        try testing.expectStringEndsWith(r.stdout, "  read-only\nbus  4294967296  core map\n" ++
            "  0x000000-0x0007FF\n  0x004000-0x0040FF\n  0x006000-0x0061FF\n  0x006200-0x0062FF  read-only\n");
    }
    try in.expectRun(&.{ "ctl", "bot", "write-ram", "bus", "0x0810", "00ff41" }, 0, "written after frame 0\n", "");
    try in.expectRun(&.{ "ctl", "bot", "read-ram", "bus", "0x1011", "2" }, 1, "", "): nothing is mapped at 0x1011 in bus\n");
    try in.expectRun(&.{ "ctl", "bot", "read-ram", "bus", "0x1811", "2" }, 0, "00001811  ff 41 " ++ comptime rep("   ", 14) ++ "  |.A|\n", "");
    try in.expectRun(&.{ "ctl", "bot", "read-ram", "system_ram", "0x11", "2" }, 0, "00000011  ff 41 " ++ comptime rep("   ", 14) ++ "  |.A|\n", "");
    try in.expectRun(&.{ "ctl", "bot", "write-ram", "bus", "0x6200", "00" }, 1, "", "): bus is read-only at 0x6200\n");
}

test "ctl grab-frame: the golden, over shared memory and inline" {
    inline for (.{ "xrgb8888", "rgb565" }) |format| {
        var in: Instances = try .init();
        defer in.deinit();
        defer in.killAll();
        try spawnBot(&in, &.{ "--option", "temui_test_pixel_format=" ++ format });
        try in.expectRun(&.{ "ctl", "bot", "step", "60" }, 0, "frame 60\n", "");
        const want = try Io.Dir.cwd().readFileAlloc(testing.io, @field(test_options, "golden_" ++ format), testing.allocator, .limited(1 << 20));
        defer testing.allocator.free(want);
        for ([_][]const []const u8{ &.{}, &.{"--inline"} }) |how| {
            const out = try Io.Dir.path.join(testing.allocator, &.{ Io.Dir.path.dirname(in.path).?, "f.ppm" });
            defer testing.allocator.free(out);
            const args = try std.mem.concat(testing.allocator, []const u8, &.{ &.{ "ctl", "bot", "grab-frame", "--out", out }, how });
            defer testing.allocator.free(args);
            const r = try in.run(args);
            defer r.deinit();
            try testing.expectEqualStrings("", r.stderr);
            try testing.expectStringStartsWith(r.stdout, "frame 60, 256x224: ");
            const got = try in.tmp.dir.readFileAlloc(testing.io, "f.ppm", testing.allocator, .limited(1 << 20));
            defer testing.allocator.free(got);
            try testing.expect(std.mem.eql(u8, want, got));
            try in.tmp.dir.deleteFile(testing.io, "f.ppm");
        }
    }
}

test "ctl raw: one connection for many commands" {
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    try spawnBot(&in, &.{});
    {
        const r = try in.runWith(&.{ "ctl", "bot", "raw" }, "{\"id\":1,\"cmd\":\"step\",\"n\":500}\n{\"id\":\"b\",\"cmd\":\"pause\"}");
        defer r.deinit();
        try testing.expectEqualStrings("", r.stderr);
        try testing.expectEqualStrings("{\"id\":1,\"ok\":true,\"result\":{\"frame\":500}}\n{\"id\":\"b\",\"ok\":true,\"result\":{\"frame\":500}}\n", r.stdout);
        try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, r.term);
    }
    {
        const r = try in.runWith(&.{ "ctl", "bot", "raw" }, "nope\n{\"id\":2,\"cmd\":\"pause\"}\n");
        defer r.deinit();
        try testing.expectEqualStrings("", r.stderr);
        try testing.expectStringEndsWith(r.stdout, "\n{\"id\":2,\"ok\":true,\"result\":{\"frame\":500}}\n");
        try testing.expectEqual(std.process.Child.Term{ .exited = 1 }, r.term);
    }
    {
        const r = try in.runWith(&.{ "ctl", "bot", "raw" }, "{\"id\":3,\"cmd\":\"kill\"}\n");
        defer r.deinit();
        try testing.expectEqualStrings("", r.stderr);
        try testing.expectEqualStrings("{\"id\":3,\"ok\":true,\"result\":{\"frame\":500}}\n", r.stdout);
        try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, r.term);
    }
    try in.waitForNone();
}

test "ctl raw ends though stdin closes after the last answer, or stays open when the instance goes" {
    const io = testing.io;
    const patience: Io.Timeout = .{ .duration = .{ .raw = wait.default_timeout, .clock = .awake } };
    const answer = "{\"id\":1,\"ok\":true,\"result\":{\"frame\":0}}\n";
    for ([_]enum { stdin, instance }{ .stdin, .instance }) |ends_first| {
        var in: Instances = try .init();
        defer in.deinit();
        defer in.killAll();
        try spawnBot(&in, &.{});
        var child = try in.spawnPiped(&.{ "ctl", "bot", "raw" }, .pipe);
        defer child.kill(io);
        var buf: Io.File.MultiReader.Buffer(2) = undefined;
        var output: Io.File.MultiReader = undefined;
        output.init(testing.allocator, io, buf.toStreams(), &.{ child.stdout.?, child.stderr.? });
        defer output.deinit();

        try child.stdin.?.writeStreamingAll(io, "{\"id\":1,\"cmd\":\"pause\"}\n");
        while (output.reader(0).buffered().len < answer.len) try output.fill(64, patience);
        switch (ends_first) {
            .stdin => {
                child.stdin.?.close(io);
                child.stdin = null;
            },
            .instance => in.killAll(),
        }
        while (output.fill(64, patience)) |_| {} else |err| try testing.expectEqual(error.EndOfStream, err);
        try testing.expectEqualStrings(answer, output.reader(0).buffered());
        try testing.expectEqualStrings("", output.reader(1).buffered());
        try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try child.wait(io));
    }
}

const Watching = struct {
    child: std.process.Child,
    buf: Io.File.MultiReader.Buffer(2),
    output: Io.File.MultiReader,

    const patience: Io.Timeout = .{ .duration = .{ .raw = wait.default_timeout, .clock = .awake } };

    fn init(w: *Watching, in: *const Instances, places: []const []const u8) !void {
        const args = try std.mem.concat(testing.allocator, []const u8, &.{ &.{ "ctl", "bot", "watch-ram" }, places });
        defer testing.allocator.free(args);
        w.child = try in.spawnPiped(args, .ignore);
        w.output.init(testing.allocator, testing.io, w.buf.toStreams(), &.{ w.child.stdout.?, w.child.stderr.? });
    }

    fn deinit(w: *Watching) void {
        w.output.deinit();
        w.child.kill(testing.io);
    }

    fn waitForLines(w: *Watching, n: usize) !void {
        while (std.mem.countScalar(u8, w.output.reader(0).buffered(), '\n') < n) try w.output.fill(64, patience);
    }

    fn end(w: *Watching, code: u8) !void {
        while (w.output.fill(64, patience)) |_| {} else |err| try testing.expectEqual(error.EndOfStream, err);
        errdefer std.debug.print("stdout: {s}\nstderr: {s}\n", .{ w.output.reader(0).buffered(), w.output.reader(1).buffered() });
        try testing.expectEqual(std.process.Child.Term{ .exited = code }, try w.child.wait(testing.io));
    }

    fn expect(w: *Watching, stdout: []const u8, stderr: []const u8) !void {
        try testing.expectEqualStrings(stdout, w.output.reader(0).buffered());
        if (stderr.len == 0) try testing.expectEqualStrings("", w.output.reader(1).buffered());
        try testing.expect(std.mem.find(u8, w.output.reader(1).buffered(), stderr) != null);
    }
};

test "ctl watch-ram: every frame of a stepped run, until it exits" {
    const Case = struct { places: []const []const u8, now: []const u8, later: []const u8 };
    for ([_]Case{
        .{
            .places = &.{ "save_ram", "0", "4", "system_ram", "0x7F0", "2" },
            .now = "0  00000000  00ff\n",
            .later = "1  01000000  00ff\n2  02000000  00ff\n3  03000000  00ff\n",
        },
        .{
            .places = &.{ "--on-change", "save_ram", "1", "1" },
            .now = "0  00\n",
            .later = "",
        },
        .{
            .places = &.{ "save_ram", "0", "1", "--json" },
            .now = "{\"id\":2,\"ok\":true,\"result\":{\"frame\":0,\"data\":[\"AA==\"]}}\n",
            .later = "{\"event\":\"ram\",\"frame\":1,\"skipped\":0,\"data\":[\"AQ==\"]}\n" ++
                "{\"event\":\"ram\",\"frame\":2,\"skipped\":0,\"data\":[\"Ag==\"]}\n" ++
                "{\"event\":\"ram\",\"frame\":3,\"skipped\":0,\"data\":[\"Aw==\"]}\n" ++
                "{\"event\":\"exit\",\"reason\":\"kill\",\"frame\":3}\n",
        },
    }) |case| {
        var in: Instances = try .init();
        defer in.deinit();
        defer in.killAll();
        try spawnBot(&in, &.{});
        try in.expectRun(&.{ "ctl", "bot", "write-ram", "system_ram", "0x7F0", "00ff" }, 0, "written after frame 0\n", "");
        var w: Watching = undefined;
        try w.init(&in, case.places);
        defer w.deinit();
        try w.waitForLines(1);
        try in.expectRun(&.{ "ctl", "bot", "step", "3" }, 0, "frame 3\n", "");
        try in.expectRun(&.{ "ctl", "bot", "kill" }, 0, "killed at frame 3\n", "");
        try w.end(0);
        const want = try std.mem.concat(testing.allocator, u8, &.{ case.now, case.later });
        defer testing.allocator.free(want);
        try w.expect(want, "");
    }
}

test "ctl watch-ram: a refused watch" {
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    try spawnBot(&in, &.{});
    try in.expectRun(&.{ "ctl", "bot", "watch-ram", "save_ram", "0", "1", "bus", "0", "1" }, 1, "", "there is no memory space 'bus' here\n");
    try in.expectRun(&.{ "ctl", "bot", "watch-ram", "save_ram", "0x2000", "1", "--json" }, 1, "{\"id\":2,\"ok\":false,\"error\":{\"code\":\"out_of_range\",\"message\":\"'reads'[0]: save_ram has 8192 bytes; 1 at 8192 go past its end\"}}\n", "");
}

test "ctl watch-ram: Ctrl-C ends it with whole lines, paused or running" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    for ([_][]const []const u8{ &.{}, &.{ "ctl", "bot", "resume" } }) |before| {
        var in: Instances = try .init();
        defer in.deinit();
        defer in.killAll();
        try spawnBot(&in, &.{});
        var w: Watching = undefined;
        try w.init(&in, &.{ "save_ram", "0", "4" });
        defer w.deinit();
        try w.waitForLines(1);
        if (before.len > 0) {
            const r = try in.run(before);
            defer r.deinit();
            try w.waitForLines(20);
        }
        try testing.expectEqual(0, std.c.kill(w.child.id.?, .INT));
        try w.end(0);
        const stdout = w.output.reader(0).buffered();
        try testing.expectStringEndsWith(stdout, "\n");
        try testing.expectEqualStrings("", w.output.reader(1).buffered());
        var lines = std.mem.splitScalar(u8, stdout[0 .. stdout.len - 1], '\n');
        var frame: u32 = 0;
        while (lines.next()) |l| : (frame += 1) {
            var buf: [32]u8 = undefined;
            const value = std.mem.toBytes(std.mem.nativeToLittle(u32, frame));
            try testing.expectEqualStrings(try std.mem.print(&buf, "{d}  {x}", .{ frame, &value }), l);
        }
    }
}

test "ctl watch-ram: a reader that goes ends it" {
    const io = testing.io;
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    try spawnBot(&in, &.{});
    try in.expectRun(&.{ "ctl", "bot", "resume" }, 0, "running from frame 0\n", "");
    var child = try in.spawnPiped(&.{ "ctl", "bot", "watch-ram", "save_ram", "0", "4" }, .ignore);
    defer child.kill(io);
    child.stdout.?.close(io);
    child.stdout = null;
    var buf: [256]u8 = undefined;
    var stderr = child.stderr.?.readerStreaming(io, &buf);
    const said = try stderr.interface.allocRemaining(testing.allocator, .limited(1 << 16));
    defer testing.allocator.free(said);
    try testing.expectEqualStrings("temui: can't write to stdout, so the watch has ended\n", said);
    try testing.expectEqual(std.process.Child.Term{ .exited = 1 }, try child.wait(io));
}

test "ctl watch-ram: an instance that goes without an exit event" {
    var in: Instances = try .init();
    defer in.deinit();
    var instance = try in.spawn(&.{ "run", "--headless", "--rom", test_options.testcore_rom, "--paused", "--name", "bot" });
    defer instance.kill(testing.io);
    testing.allocator.free(try in.waitForOne());
    var w: Watching = undefined;
    try w.init(&in, &.{ "save_ram", "0", "1" });
    defer w.deinit();
    try w.waitForLines(1);
    if (builtin.os.tag == .windows) {
        instance.kill(testing.io);
    } else {
        try testing.expectEqual(0, std.c.kill(instance.id.?, .KILL));
        _ = try instance.wait(testing.io);
    }
    try w.end(1);
    try w.expect("0  00\n", "(bot) has ended, or closed the connection\n");
}

test "ctl: an ambiguous instance" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const meta: registry.Metadata = .{ .id = "abcdef", .name = "bot", .pid = 1, .kind = .run, .protocol = 1, .temui = "", .rom = "", .core = "", .started = 0, .socket = "" };
    var other = meta;
    other.id = "abcxyz";
    other.name = null;
    const entries = [_]registry.Entry{ .{ .id = "abcdef".*, .meta = meta }, .{ .id = "abcxyz".*, .meta = other } };
    var buf: [256]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    var r: Run = .{ .arena = arena.allocator(), .io = testing.io, .ctl = &.{ .instance = "abc" }, .stdout = undefined, .stderr = &w };
    try testing.expectError(error.Failed, r.find(&entries));
    try testing.expectEqualStrings("temui: 'abc' could be abcdef (bot) or abcxyz\n", w.buffered());
}
