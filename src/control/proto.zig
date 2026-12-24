//! The control protocol's messages (D6, `docs/protocol.md`): one JSON object
//! per line, both ways. Pure: bytes in, typed values out, and back.
//!
//! The instance reads requests strictly (`parseRequest`): an unknown field
//! or command is an error, so a typo or something an older instance lacks is
//! never silently ignored. The client reads replies and events leniently
//! (`parseMessage`), since a newer instance may add to them.
//!
//! `Command` is the one list of commands: `Args` and `Result` have a field
//! for each, and `hello` reports it.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Stringify = std.json.Stringify;
const host = @import("../libretro/host.zig");
const map = @import("../controls/map.zig");
const Pacer = @import("../play/Pacer.zig");
const layout = @import("../saves/layout.zig");
const names = @import("../saves/names.zig");
const schema = @import("../config/schema.zig");
const registry = @import("registry.zig");
const term_text = @import("../term/text.zig");

/// The one version this temui speaks.
pub const version: u32 = 1;

/// The longest request line.
pub const max_request = 4 * 1024 * 1024;
/// The most output kept for a client that isn't reading, and so the longest
/// reply line.
pub const max_output = 8 * 1024 * 1024;
/// The most bytes one `read_ram` or `write_ram` moves.
pub const max_ram = 1024 * 1024;
pub const max_step = 1_000_000;
/// Frame events per second.
pub const max_fps: f64 = 240;

pub const Command = enum {
    hello,
    info,
    pause,
    @"resume",
    step,
    set_speed,
    set_input,
    save_state,
    load_state,
    memory,
    read_ram,
    write_ram,
    grab_frame,
    attach,
    set_viewer_fps,
    detach,
    kill,
};

pub const ErrorCode = enum {
    handshake_required,
    unsupported_protocol,
    invalid_json,
    invalid_request,
    unknown_command,
    invalid_state,
    frame_in_past,
    queue_full,
    out_of_range,
    unsupported,
    io_error,
    too_many_clients,
    line_too_long,
    in_use,
    no_save_dir,

    /// Whether the instance closes the connection after it.
    pub fn closes(c: ErrorCode) bool {
        return switch (c) {
            .unsupported_protocol, .too_many_clients, .line_too_long => true,
            else => false,
        };
    }
};

// ---- Values --------------------------------------------------------------

/// A request's id: the client's choice, echoed in the reply.
pub const Id = union(enum) {
    integer: i64,
    string: []const u8,

    fn from(v: Value) ?Id {
        return switch (v) {
            .integer => |i| .{ .integer = i },
            .string => |s| .{ .string = s },
            else => null,
        };
    }

    pub fn eql(a: Id, b: Id) bool {
        return switch (a) {
            .integer => |i| b == .integer and b.integer == i,
            .string => |s| b == .string and std.mem.eql(u8, b.string, s),
        };
    }

    pub fn jsonStringify(id: Id, jw: anytype) !void {
        switch (id) {
            inline else => |v| try jw.write(v),
        }
    }
};

/// `2`, `0.5` or `"max"`.
pub const Speed = struct {
    value: Pacer.Speed,

    const wants = std.fmt.comptimePrint("a number from {d} to {d}, or \"max\"", .{ schema.min_number, schema.max_number });

    fn from(_: Allocator, v: Value) Allocator.Error!?Speed {
        if (v == .string) return if (std.mem.eql(u8, v.string, "max")) .{ .value = .max } else null;
        const x = number(v) orelse return null;
        if (x < schema.min_number or x > schema.max_number) return null;
        return .{ .value = .{ .x = x } };
    }

    pub fn jsonStringify(s: Speed, jw: anytype) !void {
        switch (s.value) {
            .x => |x| try jw.write(x),
            .max => try jw.write("max"),
        }
    }

    pub fn jsonParseFromValue(gpa: Allocator, v: Value, _: std.json.ParseOptions) !Speed {
        return try from(gpa, v) orelse error.UnexpectedToken;
    }
};

/// Every button's state. Read from `{"a": true}` (the ones not named are
/// up) or `["a"]`, the buttons that are down.
pub const Buttons = struct {
    down: host.Buttons = @splat(false),

    const wants = "a list of pressed buttons, or an object of button to true or false (" ++
        term_text.joinList(@typeInfo(map.Button).@"enum".field_names, " or ") ++ ")";

    pub fn of(pressed: []const map.Button) Buttons {
        var b: Buttons = .{};
        for (pressed) |p| b.down[@backingInt(p)] = true;
        return b;
    }

    fn from(_: Allocator, v: Value) Allocator.Error!?Buttons {
        var b: Buttons = .{};
        switch (v) {
            .array => |a| for (a.items) |e| {
                if (e != .string) return null;
                const p = std.meta.stringToEnum(map.Button, e.string) orelse return null;
                b.down[@backingInt(p)] = true;
            },
            .object => |o| for (o.keys(), o.values()) |name, on| {
                if (on != .bool) return null;
                const p = std.meta.stringToEnum(map.Button, name) orelse return null;
                b.down[@backingInt(p)] = on.bool;
            },
            else => return null,
        }
        return b;
    }

    pub fn jsonStringify(b: Buttons, jw: anytype) !void {
        try jw.beginArray();
        for (std.enums.values(map.Button)) |p| if (b.down[@backingInt(p)]) try jw.write(@tagName(p));
        try jw.endArray();
    }
};

/// Bytes, base64 (standard alphabet, padded) on the wire.
pub const Bytes = struct {
    bytes: []const u8,

    const wants = "base64";

    fn from(arena: Allocator, v: Value) Allocator.Error!?Bytes {
        if (v != .string) return null;
        const decoder = std.base64.standard.Decoder;
        const out = try arena.alloc(u8, decoder.calcSizeForSlice(v.string) catch return null);
        decoder.decode(out, v.string) catch return null;
        return .{ .bytes = out };
    }

    /// Encoded straight into the output: a frame isn't copied on the way.
    pub fn jsonStringify(b: Bytes, jw: anytype) !void {
        try jw.beginWriteRaw();
        try jw.writer.writeByte('"');
        try std.base64.standard.Encoder.encodeWriter(jw.writer, b.bytes);
        try jw.writer.writeByte('"');
        jw.endWriteRaw();
    }

    pub fn jsonParseFromValue(gpa: Allocator, v: Value, _: std.json.ParseOptions) !Bytes {
        return try from(gpa, v) orelse error.UnexpectedToken;
    }
};

/// The slots by name; the numbered ones are plain numbers.
const NamedSlot = enum { quick, @"resume" };

/// `1` to `9`, `"quick"` or `"resume"`.
pub const Slot = union(enum) {
    n: u8,
    named: NamedSlot,

    const wants = "1 to 9, \"quick\" or \"resume\"";

    fn from(_: Allocator, v: Value) Allocator.Error!?Slot {
        return switch (v) {
            .integer => |i| if (i >= 1 and i <= 9) .{ .n = @intCast(i) } else null,
            .string => |s| .{ .named = std.meta.stringToEnum(NamedSlot, s) orelse return null },
            else => null,
        };
    }

    pub fn jsonStringify(s: Slot, jw: anytype) !void {
        switch (s) {
            .n => |n| try jw.write(n),
            .named => |t| try jw.write(@tagName(t)),
        }
    }
};

/// The memory spaces of this version. Requests carry the name as text: one
/// this temui doesn't know is `unsupported`, like one the core lacks.
pub const Space = enum { save_ram, rtc, system_ram, video_ram };

pub const Transport = enum { shm, @"inline" };

pub const SpeedStep = enum { faster, slower };

// ---- Requests ------------------------------------------------------------

pub const Empty = struct {};

/// Each command's request fields. A struct's `check` says what is wrong with
/// values that have the right types; `pub`, or `@hasDecl` misses it.
pub const Args = union(Command) {
    hello: struct {
        protocol: u32,
        /// Who is connecting, for the log.
        client: ?[]const u8 = null,
    },
    info: Empty,
    pause: Empty,
    @"resume": Empty,
    step: struct {
        n: u32,

        pub fn check(a: @This()) ?[]const u8 {
            if (a.n >= 1 and a.n <= max_step) return null;
            return std.fmt.comptimePrint("field 'n' must be from 1 to {d}", .{max_step});
        }
    },
    set_speed: SetSpeed,
    set_input: struct {
        port: u32,
        buttons: Buttons,
        /// The first frame it is in effect for; null: the next one run.
        frame: ?u64 = null,

        pub fn check(a: @This()) ?[]const u8 {
            if (a.port < host.max_ports) return null;
            return std.fmt.comptimePrint("field 'port' must be from 0 to {d}", .{host.max_ports - 1});
        }
    },
    save_state: StateRef(.save),
    load_state: StateRef(.load),
    memory: Empty,
    read_ram: struct {
        space: []const u8,
        addr: u64,
        len: u64,

        pub fn check(a: @This()) ?[]const u8 {
            return if (a.len > max_ram) std.fmt.comptimePrint("field 'len' must be at most {d}", .{max_ram}) else null;
        }
    },
    write_ram: struct {
        space: []const u8,
        addr: u64,
        data: Bytes,

        pub fn check(a: @This()) ?[]const u8 {
            return if (a.data.bytes.len > max_ram) std.fmt.comptimePrint("field 'data' must hold at most {d} bytes", .{max_ram}) else null;
        }
    },
    grab_frame: struct { transport: Transport = .shm },
    attach: Fps,
    set_viewer_fps: Fps,
    detach: Empty,
    kill: struct { force: bool = false },
};

/// A speed, or a step along the ladder the speed keys walk.
pub const SetSpeed = struct {
    speed: ?Speed = null,
    step: ?SpeedStep = null,

    pub fn check(a: SetSpeed) ?[]const u8 {
        return if ((a.speed == null) == (a.step == null)) "give either 'speed' or 'step'" else null;
    }

    /// The speed it sets when the current one is `now`.
    pub fn target(a: SetSpeed, now: Pacer.Speed) Pacer.Speed {
        if (a.speed) |s| return s.value;
        return switch (a.step.?) {
            .faster => now.faster(),
            .slower => now.slower(),
        };
    }
};

pub const Fps = struct {
    fps: f64,

    /// Low enough for any use, and far from overflowing the time between
    /// two events.
    const min = schema.min_number;

    pub fn check(a: Fps) ?[]const u8 {
        if (a.fps >= min and a.fps <= max_fps) return null;
        return std.fmt.comptimePrint("field 'fps' must be from {d} to {d}", .{ min, max_fps });
    }
};

/// Which state to save or load: one of the three.
fn StateRef(comptime verb: enum { save, load }) type {
    return struct {
        slot: ?Slot = null,
        name: ?[]const u8 = null,
        /// Absolute.
        path: ?[]const u8 = null,

        const Ref = @This();

        pub fn target(a: Ref) layout.StateArg {
            if (a.path) |p| return .{ .path = p };
            if (a.name) |n| return .{ .which = .{ .named = n } };
            return .{ .which = switch (a.slot.?) {
                .n => |n| .{ .slot = n },
                .named => |s| switch (s) {
                    .quick => .quick,
                    .@"resume" => .@"resume",
                },
            } };
        }

        pub fn check(a: Ref) ?[]const u8 {
            const given = @as(u8, @intFromBool(a.slot != null)) + @intFromBool(a.name != null) + @intFromBool(a.path != null);
            if (given != 1) return "give one of 'slot', 'name' and 'path'";
            if (a.name) |n| if (names.validate(n)) |p| return p.message();
            if (a.path) |p| {
                if (!Io.Dir.path.isAbsolute(p)) return "field 'path' must be an absolute path";
                if (std.mem.findScalar(u8, p, 0) != null) return "field 'path' can't hold a NUL";
            }
            if (verb == .save) if (a.slot) |s| if (s == .named and s.named == .@"resume")
                return "the resume state is written when the game ends; save to another slot";
            return null;
        }
    };
}

pub const Request = struct {
    id: Id,
    args: Args,
};

/// What an error reply says.
pub const Failure = struct {
    code: ErrorCode,
    message: []const u8,
    /// `unsupported_protocol`: the versions the instance speaks.
    supported: ?[]const u32 = null,
    /// `invalid_state` for a `step` cut short: the last frame run.
    frame: ?u64 = null,
    /// `in_use`: how many other connections watch.
    viewers: ?u32 = null,
};

/// A connection starts with `hello`.
pub const Handshake = enum { waiting, done };

pub const Incoming = union(enum) {
    request: Request,
    refused: struct {
        /// Null when the line had no usable one.
        id: ?Id,
        failure: Failure,
    },
};

/// Reads one request line. `hs` moves on with a good `hello`; until then
/// everything else is refused, whatever it holds. What it returns lives in
/// `arena` (and `line`).
pub fn parseRequest(arena: Allocator, line: []const u8, hs: *Handshake) Allocator.Error!Incoming {
    var d: Decoder = .{ .arena = arena };
    const args = d.request(line, hs.*) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Refused => return .{ .refused = .{ .id = d.id, .failure = d.failure } },
    };
    if (args == .hello) hs.* = .done;
    return .{ .request = .{ .id = d.id.?, .args = args } };
}

const Decoder = struct {
    arena: Allocator,
    id: ?Id = null,
    /// Set with error.Refused.
    failure: Failure = undefined,

    const Error = error{ OutOfMemory, Refused };

    fn refuse(d: *Decoder, code: ErrorCode, comptime fmt: []const u8, args: anytype) Error {
        d.failure = .{ .code = code, .message = try d.arena.print(fmt, args) };
        return error.Refused;
    }

    fn request(d: *Decoder, line: []const u8, hs: Handshake) Error!Args {
        if (!std.unicode.utf8ValidateSlice(line)) return d.refuse(.invalid_json, "the line isn't valid UTF-8", .{});
        const v = std.json.parseFromSliceLeaky(Value, d.arena, line, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.DuplicateField => return d.refuse(.invalid_request, "a field is given twice", .{}),
            else => return d.refuse(.invalid_json, "the line isn't valid JSON", .{}),
        };
        if (v != .object) return d.refuse(.invalid_request, "a request is a JSON object", .{});
        const o = &v.object;
        if (o.get("id")) |id| d.id = .from(id);

        const cmd_value: Value = o.get("cmd") orelse .null;
        const cmd: ?Command = if (cmd_value == .string) std.meta.stringToEnum(Command, cmd_value.string) else null;
        if (hs == .waiting and cmd != .hello) return d.refuse(.handshake_required, "the first request must be 'hello'", .{});
        if (d.id == null) return d.refuse(.invalid_request, "field 'id' must be a whole number or a string", .{});
        if (cmd_value != .string) return d.refuse(.invalid_request, "field 'cmd' must be a string", .{});
        const c = cmd orelse return d.refuse(.unknown_command, "unknown command '{s}'", .{shown(cmd_value.string)});

        // Before the other fields: another version's `hello` may have more.
        if (c == .hello) if (o.get("protocol")) |p| if (p == .integer and p.integer != version) {
            d.failure = .{
                .code = .unsupported_protocol,
                .message = try d.arena.print("protocol {d} isn't supported; this instance speaks {d}", .{ p.integer, version }),
                .supported = &.{version},
            };
            return error.Refused;
        };
        switch (c) {
            inline else => |t| return @unionInit(Args, @tagName(t), try d.fields(@FieldType(Args, @tagName(t)), o)),
        }
    }

    fn fields(d: *Decoder, T: type, o: *const std.json.ObjectMap) Error!T {
        const info = @typeInfo(T).@"struct";
        for (o.keys()) |key| {
            if (std.mem.eql(u8, key, "id") or std.mem.eql(u8, key, "cmd")) continue;
            inline for (info.field_names) |name| {
                if (std.mem.eql(u8, key, name)) break;
            } else return d.refuse(.invalid_request, "unknown field '{s}'", .{shown(key)});
        }
        var r: T = undefined;
        inline for (info.field_names, info.field_types, info.field_attrs) |name, F, attrs| {
            const optional = @typeInfo(F) == .optional;
            const Child = if (optional) @typeInfo(F).optional.child else F;
            var given = o.get(name);
            if (optional and given != null and given.? == .null) given = null;
            @field(r, name) = if (given) |v|
                try d.value(Child, v) orelse return d.refuse(.invalid_request, "field '{s}' must be {s}", .{ name, comptime wantsOf(Child) })
            else
                attrs.defaultValue(F) orelse return d.refuse(.invalid_request, "missing field '{s}'", .{name});
        }
        if (@hasDecl(T, "check")) if (r.check()) |why| return d.refuse(.invalid_request, "{s}", .{why});
        return r;
    }

    /// Stricter than std.json, which takes `"5"` or `5.0` for a whole
    /// number. Null: not a `T`.
    fn value(d: *Decoder, T: type, v: Value) Allocator.Error!?T {
        if (T == []const u8) return if (v == .string) v.string else null;
        return switch (@typeInfo(T)) {
            .bool => if (v == .bool) v.bool else null,
            .int => switch (v) {
                .integer => |i| std.math.cast(T, i),
                // Past an i64.
                .number_string => |s| std.fmt.parseInt(T, s, 10) catch null,
                else => null,
            },
            .float => number(v),
            .@"enum" => if (v == .string) std.meta.stringToEnum(T, v.string) else null,
            else => T.from(d.arena, v),
        };
    }
};

fn wantsOf(T: type) []const u8 {
    if (T == []const u8) return "a string";
    return switch (@typeInfo(T)) {
        .bool => "true or false",
        .int => "a whole number, 0 or more",
        .float => "a number",
        .@"enum" => term_text.joinList(term_text.quoted(@typeInfo(T).@"enum".field_names), " or "),
        else => T.wants,
    };
}

fn number(v: Value) ?f64 {
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => null,
    };
}

/// A client's text as an error message repeats it.
fn shown(s: []const u8) []const u8 {
    return term_text.utf8Cut(s, 64);
}

/// Writes `r` as a line: the client's side of `parseRequest`.
pub fn writeRequest(w: *Io.Writer, r: Request) Io.Writer.Error!void {
    var jw: Stringify = .{ .writer = w, .options = .{ .emit_null_optional_fields = false } };
    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(r.id);
    try jw.objectField("cmd");
    try jw.write(@tagName(r.args));
    switch (r.args) {
        inline else => |a| try writeFields(&jw, a),
    }
    try jw.endObject();
    try w.writeByte('\n');
}

fn writeFields(jw: *Stringify, v: anytype) Io.Writer.Error!void {
    inline for (@typeInfo(@TypeOf(v)).@"struct".field_names) |name| {
        const f = @field(v, name);
        if (@typeInfo(@TypeOf(f)) != .optional or f != null) {
            try jw.objectField(name);
            try jw.write(f);
        }
    }
}

// ---- Replies and events --------------------------------------------------

/// The last frame run.
pub const At = struct { frame: u64 };

pub const Hello = struct {
    protocol: u32 = version,
    /// temui's version.
    temui: []const u8,
    instance: registry.Metadata,
    /// The commands it takes. Text: a newer instance has more.
    commands: []const []const u8 = @typeInfo(Command).@"enum".field_names,
};

pub const SpaceInfo = struct {
    /// Text, as a newer instance may have more than `Space`.
    space: []const u8,
    size: u64,
};

pub const Info = struct {
    id: []const u8,
    name: ?[]const u8,
    pid: u32,
    kind: registry.Kind,
    detached: bool,
    rom: []const u8,
    core: []const u8,
    system: ?[]const u8,
    /// The last frame run (0: none yet).
    frame: u64,
    /// `--frames N`.
    frame_limit: ?u64,
    /// `frame / frame_limit`, 0 to 1.
    progress: ?f64,
    paused: bool,
    /// Something is over the game (the browser, say), so it doesn't run.
    covered: bool,
    speed: Speed,
    /// Frames run per second, measured.
    fps: f64,
    /// Seconds since it started.
    uptime: f64,
    /// Attached connections, the asking one included.
    viewers: u32,
    /// Whether the asking connection is one of them.
    you_attached: bool,
    /// The directory it saves to; null: a headless run without `--persist`.
    persist: ?[]const u8,
    spaces: []const SpaceInfo,
    /// How it can hand out frames (`Transport`).
    transports: []const []const u8,
};

/// A frame in the shared-memory file (`frame_shm.zig`): in `slot`, for as
/// long as the slot's sequence number is `seq`.
pub const ShmFrame = struct {
    transport: enum { shm } = .shm,
    frame: u64,
    width: u32,
    height: u32,
    slot: u32,
    seq: u64,
};

pub const InlineFrame = struct {
    transport: enum { @"inline" } = .@"inline",
    frame: u64,
    width: u32,
    height: u32,
    /// Packed RGB24.
    data: Bytes,
};

pub const Grab = union(Transport) {
    shm: ShmFrame,
    @"inline": InlineFrame,

    pub fn jsonStringify(g: Grab, jw: anytype) !void {
        switch (g) {
            inline else => |f| try jw.write(f),
        }
    }

    pub fn jsonParseFromValue(gpa: Allocator, v: Value, options: std.json.ParseOptions) !Grab {
        if (v != .object) return error.UnexpectedToken;
        const t = v.object.get("transport") orelse return error.MissingField;
        if (t != .string) return error.UnexpectedToken;
        switch (std.meta.stringToEnum(Transport, t.string) orelse return error.InvalidEnumTag) {
            inline else => |tag| return @unionInit(Grab, @tagName(tag), try std.json.innerParseFromValue(@FieldType(Grab, @tagName(tag)), gpa, v, options)),
        }
    }
};

/// A state's file, and the last frame run when it was saved or loaded.
pub const StateFile = struct { path: []const u8, frame: u64 };

/// Each command's `result`.
pub const Result = union(Command) {
    hello: Hello,
    info: Info,
    pause: At,
    @"resume": At,
    step: At,
    /// The speed now set.
    set_speed: struct { speed: Speed },
    /// The first frame the input is in effect for.
    set_input: At,
    save_state: StateFile,
    load_state: StateFile,
    memory: struct { spaces: []const SpaceInfo },
    read_ram: struct { frame: u64, data: Bytes },
    write_ram: At,
    grab_frame: Grab,
    attach: Viewing,
    set_viewer_fps: Viewing,
    detach: struct { viewers: u32 },
    kill: At,
};

pub const Viewing = struct {
    fps: f64,
    /// Attached connections, this one included.
    viewers: u32,
};

pub const ExitReason = enum {
    frame_limit,
    kill,
    signal,
    /// The player quit or closed the game, or `play --duration` ended.
    quit,
    @"error",
};

pub const EventKind = enum { frame, exit };

/// What subscribed connections are sent unasked.
pub const Event = union(EventKind) {
    frame: ShmFrame,
    exit: Exit,
};

/// Why the instance ends, and the last frame run.
pub const Exit = struct { reason: ExitReason, frame: u64 };

pub fn writeReply(w: *Io.Writer, id: Id, result: Result) Io.Writer.Error!void {
    var jw: Stringify = .{ .writer = w };
    try beginReply(&jw, id, true);
    try jw.objectField("result");
    switch (result) {
        inline else => |r| try jw.write(r),
    }
    try jw.endObject();
    try w.writeByte('\n');
}

/// `id` is null for an error that answers no request, or one whose id
/// couldn't be read.
pub fn writeError(w: *Io.Writer, id: ?Id, f: Failure) Io.Writer.Error!void {
    var jw: Stringify = .{ .writer = w, .options = .{ .emit_null_optional_fields = false } };
    try beginReply(&jw, id, false);
    try jw.objectField("error");
    try jw.write(f);
    try jw.endObject();
    try w.writeByte('\n');
}

fn beginReply(jw: *Stringify, id: ?Id, ok: bool) Io.Writer.Error!void {
    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(id);
    try jw.objectField("ok");
    try jw.write(ok);
}

pub fn writeEvent(w: *Io.Writer, e: Event) Io.Writer.Error!void {
    var jw: Stringify = .{ .writer = w };
    try jw.beginObject();
    try jw.objectField("event");
    try jw.write(@tagName(e));
    switch (e) {
        inline else => |v| try writeFields(&jw, v),
    }
    try jw.endObject();
    try w.writeByte('\n');
}

/// What a client reads.
pub const Message = union(enum) {
    reply: struct { id: ?Id, outcome: Outcome },
    event: Event,
    /// One this temui doesn't know, by name: to be ignored.
    unknown_event: []const u8,

    pub const Outcome = union(enum) {
        /// For `parseResult`.
        ok: Value,
        failed: Refusal,
    };
};

/// An error reply as a client reads it.
pub const Refusal = struct {
    /// As sent; `known` when this temui has it too.
    code: []const u8,
    message: []const u8 = "",
    supported: ?[]const u32 = null,
    frame: ?u64 = null,
    viewers: ?u32 = null,

    pub fn known(r: Refusal) ?ErrorCode {
        return std.meta.stringToEnum(ErrorCode, r.code);
    }
};

pub const MessageError = error{ OutOfMemory, BadMessage };

const lenient: std.json.ParseOptions = .{ .ignore_unknown_fields = true };

/// Reads one line from an instance; unknown fields are ignored. What it
/// returns lives in `arena` (and `line`).
pub fn parseMessage(arena: Allocator, line: []const u8) MessageError!Message {
    const v = std.json.parseFromSliceLeaky(Value, arena, line, lenient) catch |err| return bad(err);
    if (v != .object) return error.BadMessage;
    const o = &v.object;
    if (o.get("event")) |e| {
        if (e != .string) return error.BadMessage;
        switch (std.meta.stringToEnum(EventKind, e.string) orelse return .{ .unknown_event = e.string }) {
            inline else => |t| return .{ .event = @unionInit(Event, @tagName(t), try fromValue(@FieldType(Event, @tagName(t)), arena, v)) },
        }
    }
    const id_value = o.get("id") orelse return error.BadMessage;
    const id: ?Id = if (id_value == .null) null else Id.from(id_value) orelse return error.BadMessage;
    const ok = o.get("ok") orelse return error.BadMessage;
    if (ok != .bool) return error.BadMessage;
    const body = o.get(if (ok.bool) "result" else "error") orelse return error.BadMessage;
    return .{ .reply = .{
        .id = id,
        .outcome = if (ok.bool) .{ .ok = body } else .{ .failed = try fromValue(Refusal, arena, body) },
    } };
}

/// `cmd`'s typed result, from a reply's `ok`.
pub fn parseResult(comptime cmd: Command, arena: Allocator, v: Value) MessageError!@FieldType(Result, @tagName(cmd)) {
    return fromValue(@FieldType(Result, @tagName(cmd)), arena, v);
}

fn fromValue(T: type, arena: Allocator, v: Value) MessageError!T {
    return std.json.parseFromValueLeaky(T, arena, v, lenient) catch |err| return bad(err);
}

fn bad(err: anyerror) MessageError {
    return if (err == error.OutOfMemory) error.OutOfMemory else error.BadMessage;
}

// ---- Tests -------------------------------------------------------------

const testing = std.testing;
const rep = @import("../testing/strings.zig").rep;

const abs_path = if (@import("builtin").os.tag == .windows) "C:\\s\\a.state" else "/s/a.state";

/// Reads `line` after the handshake.
fn parsed(arena: Allocator, line: []const u8) !Incoming {
    var hs: Handshake = .done;
    return parseRequest(arena, line, &hs);
}

fn expectRefused(line: []const u8, code: ErrorCode, message: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const got = try parsed(arena.allocator(), line);
    errdefer std.debug.print("for: {s}\n", .{shown(line)});
    try testing.expect(got == .refused);
    try testing.expectEqualStrings(message, got.refused.failure.message);
    try testing.expectEqual(code, got.refused.failure.code);
}

fn expectArgs(line: []const u8, want: Args) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const got = try parsed(arena.allocator(), line);
    errdefer std.debug.print("for: {s}\n", .{shown(line)});
    if (got == .refused) {
        std.debug.print("refused: {s}\n", .{got.refused.failure.message});
        return error.Refused;
    }
    try testing.expectEqualDeep(want, got.request.args);
}

test "every command's request: its wire form, and back" {
    const cases = [_]struct { Args, []const u8 }{
        .{ .{ .hello = .{ .protocol = 1, .client = "ctl" } }, "\"hello\",\"protocol\":1,\"client\":\"ctl\"" },
        .{ .{ .hello = .{ .protocol = 1 } }, "\"hello\",\"protocol\":1" },
        .{ .{ .info = .{} }, "\"info\"" },
        .{ .{ .pause = .{} }, "\"pause\"" },
        .{ .{ .@"resume" = .{} }, "\"resume\"" },
        .{ .{ .step = .{ .n = 60 } }, "\"step\",\"n\":60" },
        .{ .{ .set_speed = .{ .speed = .{ .value = .{ .x = 0.5 } } } }, "\"set_speed\",\"speed\":0.5" },
        .{ .{ .set_speed = .{ .speed = .{ .value = .max } } }, "\"set_speed\",\"speed\":\"max\"" },
        .{ .{ .set_speed = .{ .step = .faster } }, "\"set_speed\",\"step\":\"faster\"" },
        .{ .{ .set_input = .{ .port = 1, .buttons = .of(&.{ .a, .up }), .frame = 600 } }, "\"set_input\",\"port\":1,\"buttons\":[\"up\",\"a\"],\"frame\":600" },
        .{ .{ .set_input = .{ .port = 0, .buttons = .of(&.{}) } }, "\"set_input\",\"port\":0,\"buttons\":[]" },
        .{ .{ .save_state = .{ .slot = .{ .n = 3 } } }, "\"save_state\",\"slot\":3" },
        .{ .{ .save_state = .{ .slot = .{ .named = .quick } } }, "\"save_state\",\"slot\":\"quick\"" },
        .{ .{ .load_state = .{ .slot = .{ .named = .@"resume" } } }, "\"load_state\",\"slot\":\"resume\"" },
        .{ .{ .load_state = .{ .name = "boss" } }, "\"load_state\",\"name\":\"boss\"" },
        .{ .{ .memory = .{} }, "\"memory\"" },
        .{ .{ .read_ram = .{ .space = "system_ram", .addr = 0, .len = 16 } }, "\"read_ram\",\"space\":\"system_ram\",\"addr\":0,\"len\":16" },
        .{ .{ .write_ram = .{ .space = "save_ram", .addr = 9, .data = .{ .bytes = "\x00\xff" } } }, "\"write_ram\",\"space\":\"save_ram\",\"addr\":9,\"data\":\"AP8=\"" },
        .{ .{ .grab_frame = .{ .transport = .@"inline" } }, "\"grab_frame\",\"transport\":\"inline\"" },
        .{ .{ .attach = .{ .fps = 60 } }, "\"attach\",\"fps\":60" },
        .{ .{ .set_viewer_fps = .{ .fps = 0.5 } }, "\"set_viewer_fps\",\"fps\":0.5" },
        .{ .{ .detach = .{} }, "\"detach\"" },
        .{ .{ .kill = .{ .force = true } }, "\"kill\",\"force\":true" },
    };
    var seen: std.EnumSet(Command) = .empty;
    for (cases) |c| {
        seen.insert(c[0]);
        var out: Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try writeRequest(&out.writer, .{ .id = .{ .integer = 7 }, .args = c[0] });
        const want = try testing.allocator.print("{{\"id\":7,\"cmd\":{s}}}\n", .{c[1]});
        defer testing.allocator.free(want);
        try testing.expectEqualStrings(want, out.written());
        try expectArgs(want[0 .. want.len - 1], c[0]);
    }
    try testing.expect(seen.eql(.full));
}

test "request fields: other forms and defaults" {
    try expectArgs("{\"id\":1,\"cmd\":\"grab_frame\"}", .{ .grab_frame = .{ .transport = .shm } });
    try expectArgs("{\"id\":1,\"cmd\":\"kill\"}", .{ .kill = .{ .force = false } });
    // Null is the same as absent for what may be absent.
    try expectArgs("{\"id\":1,\"cmd\":\"load_state\",\"slot\":null,\"name\":\"a b\"}", .{ .load_state = .{ .name = "a b" } });
    try expectArgs("{\"buttons\":{\"a\":true,\"b\":false},\"port\":7,\"cmd\":\"set_input\",\"id\":\"x\"}\r", .{ .set_input = .{ .port = 7, .buttons = .of(&.{.a}) } });
    try expectArgs("{\"id\":1,\"cmd\":\"set_speed\",\"speed\":2}", .{ .set_speed = .{ .speed = .{ .value = .{ .x = 2 } } } });
    // Past what an i64 holds.
    try expectArgs("{\"id\":1,\"cmd\":\"set_input\",\"port\":0,\"buttons\":[],\"frame\":18446744073709551615}", .{ .set_input = .{ .port = 0, .buttons = .of(&.{}), .frame = std.math.maxInt(u64) } });
}

test "the checked commands are these, each with a check the decoder can see" {
    const checked: std.EnumSet(Command) = .initMany(&.{ .step, .set_speed, .set_input, .save_state, .load_state, .read_ram, .write_ram, .attach, .set_viewer_fps });
    inline for (comptime std.enums.values(Command)) |cmd|
        try testing.expectEqual(checked.contains(cmd), @hasDecl(@FieldType(Args, @tagName(cmd)), "check"));
}

test "wrong fields are invalid requests that say why" {
    const Case = struct { []const u8, []const u8 };
    for ([_]Case{
        .{ "\"step\"", "missing field 'n'" },
        .{ "\"step\",\"n\":0", "field 'n' must be from 1 to 1000000" },
        .{ "\"step\",\"n\":1000001", "field 'n' must be from 1 to 1000000" },
        .{ "\"step\",\"n\":\"5\"", "field 'n' must be a whole number, 0 or more" },
        .{ "\"step\",\"n\":5.0", "field 'n' must be a whole number, 0 or more" },
        .{ "\"step\",\"n\":-1", "field 'n' must be a whole number, 0 or more" },
        .{ "\"step\",\"n\":null", "field 'n' must be a whole number, 0 or more" },
        .{ "\"step\",\"n\":1,\"m\":2", "unknown field 'm'" },
        .{ "\"pause\",\"n\":1", "unknown field 'n'" },
        .{ "\"set_speed\"", "give either 'speed' or 'step'" },
        .{ "\"set_speed\",\"speed\":1,\"step\":\"faster\"", "give either 'speed' or 'step'" },
        .{ "\"set_speed\",\"speed\":0", "field 'speed' must be a number from 0.001 to 1000000, or \"max\"" },
        .{ "\"set_speed\",\"step\":\"up\"", "field 'step' must be \"faster\" or \"slower\"" },
        .{ "\"set_input\",\"port\":8,\"buttons\":[]", "field 'port' must be from 0 to 7" },
        .{ "\"set_input\",\"port\":0,\"buttons\":[\"z\"]", "field 'buttons' must be " ++ Buttons.wants },
        .{ "\"set_input\",\"port\":0,\"buttons\":{\"a\":1}", "field 'buttons' must be " ++ Buttons.wants },
        .{ "\"save_state\"", "give one of 'slot', 'name' and 'path'" },
        .{ "\"save_state\",\"slot\":1,\"name\":\"a\"", "give one of 'slot', 'name' and 'path'" },
        .{ "\"save_state\",\"slot\":10", "field 'slot' must be 1 to 9, \"quick\" or \"resume\"" },
        .{ "\"save_state\",\"slot\":\"resume\"", "the resume state is written when the game ends; save to another slot" },
        .{ "\"save_state\",\"name\":\"../a\"", names.Problem.bad_char.message() },
        .{ "\"load_state\",\"path\":\"a.state\"", "field 'path' must be an absolute path" },
        .{ "\"read_ram\",\"space\":\"system_ram\",\"addr\":0,\"len\":1048577", "field 'len' must be at most 1048576" },
        .{ "\"write_ram\",\"space\":\"system_ram\",\"addr\":0,\"data\":\"A\"", "field 'data' must be base64" },
        .{ "\"grab_frame\",\"transport\":\"tcp\"", "field 'transport' must be \"shm\" or \"inline\"" },
        .{ "\"attach\",\"fps\":0", "field 'fps' must be from 0.001 to 240" },
        .{ "\"attach\",\"fps\":241", "field 'fps' must be from 0.001 to 240" },
        .{ "\"kill\",\"force\":1", "field 'force' must be true or false" },
    }) |c| {
        const line = try testing.allocator.print("{{\"id\":1,\"cmd\":{s}}}", .{c[0]});
        defer testing.allocator.free(line);
        try expectRefused(line, .invalid_request, c[1]);
    }
}

test "a write past 1 MiB is refused; exactly 1 MiB isn't" {
    const gpa = testing.allocator;
    const data = try gpa.alloc(u8, max_ram + 1);
    defer gpa.free(data);
    @memset(data, 0xa5);
    for ([_]usize{ max_ram, max_ram + 1 }) |n| {
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        const args: Args = .{ .write_ram = .{ .space = "system_ram", .addr = 0, .data = .{ .bytes = data[0..n] } } };
        try writeRequest(&out.writer, .{ .id = .{ .integer = 1 }, .args = args });
        const line = std.mem.trimEnd(u8, out.written(), "\n");
        try testing.expect(line.len <= max_request);
        if (n <= max_ram) try expectArgs(line, args) else try expectRefused(line, .invalid_request, "field 'data' must hold at most 1048576 bytes");
    }
}

test "a state's path, name or slot" {
    const S = @FieldType(Args, "load_state");
    try testing.expectEqualStrings(abs_path, (S{ .path = abs_path }).target().path);
    try testing.expectEqual(null, (S{ .path = abs_path }).check());
    try testing.expect((S{ .path = abs_path ++ "\x00" }).check() != null);
    try testing.expect((S{ .name = "boss" }).target().which.eql(.{ .named = "boss" }));
    try testing.expect((S{ .slot = .{ .n = 2 } }).target().which.eql(.{ .slot = 2 }));
    try testing.expect((S{ .slot = .{ .named = .quick } }).target().which.eql(.quick));
    try testing.expect((S{ .slot = .{ .named = .@"resume" } }).target().which.eql(.@"resume"));
}

test "a speed change walks the speed keys' ladder" {
    try testing.expect((SetSpeed{ .step = .faster }).target(.normal).eql(.{ .x = 2 }));
    try testing.expect((SetSpeed{ .step = .slower }).target(.max).eql(.{ .x = 8 }));
    try testing.expect((SetSpeed{ .speed = .{ .value = .max } }).target(.normal).eql(.max));
}

test "lines that aren't requests" {
    try expectRefused("", .invalid_json, "the line isn't valid JSON");
    try expectRefused("{\"id\":1", .invalid_json, "the line isn't valid JSON");
    try expectRefused("{} {}", .invalid_json, "the line isn't valid JSON");
    try expectRefused("{\"id\":1,\"cmd\":\"\xff\"}", .invalid_json, "the line isn't valid UTF-8");
    try expectRefused("[1]", .invalid_request, "a request is a JSON object");
    try expectRefused("{\"id\":1,\"id\":2,\"cmd\":\"info\"}", .invalid_request, "a field is given twice");
    try expectRefused("{\"cmd\":\"info\"}", .invalid_request, "field 'id' must be a whole number or a string");
    try expectRefused("{\"id\":1.5,\"cmd\":\"info\"}", .invalid_request, "field 'id' must be a whole number or a string");
    try expectRefused("{\"id\":1}", .invalid_request, "field 'cmd' must be a string");
    try expectRefused("{\"id\":1,\"cmd\":\"fly\"}", .unknown_command, "unknown command 'fly'");
    // A long name is cut, not in the middle of a character.
    try expectRefused("{\"id\":1,\"cmd\":\"" ++ comptime rep("a", 63) ++ "é\"}", .unknown_command, "unknown command '" ++ comptime rep("a", 63) ++ "'");
}

test "a refusal echoes the id when there is one" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expect((try parsed(a, "{\"cmd\":\"fly\",\"id\":\"q\"}")).refused.id.?.eql(.{ .string = "q" }));
    try testing.expect((try parsed(a, "{\"id\":-3,\"cmd\":\"step\"}")).refused.id.?.eql(.{ .integer = -3 }));
    try testing.expectEqual(null, (try parsed(a, "nope")).refused.id);
}

test "the handshake comes first" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var hs: Handshake = .waiting;
    // Whatever else is wrong with it.
    for ([_][]const u8{ "{\"id\":1,\"cmd\":\"info\"}", "{\"id\":1,\"cmd\":\"fly\"}", "{\"id\":1,\"cmd\":\"step\"}", "{\"id\":1}" }) |line| {
        const got = try parseRequest(a, line, &hs);
        try testing.expectEqual(ErrorCode.handshake_required, got.refused.failure.code);
        try testing.expect(got.refused.id.?.eql(.{ .integer = 1 }));
    }
    try testing.expectEqual(ErrorCode.invalid_json, (try parseRequest(a, "{", &hs)).refused.failure.code);
    // A bad hello doesn't count either.
    try testing.expectEqual(ErrorCode.invalid_request, (try parseRequest(a, "{\"id\":1,\"cmd\":\"hello\"}", &hs)).refused.failure.code);
    // Another version's, with fields this one doesn't have.
    const other = (try parseRequest(a, "{\"id\":1,\"cmd\":\"hello\",\"protocol\":2,\"token\":\"x\"}", &hs)).refused.failure;
    try testing.expectEqual(ErrorCode.unsupported_protocol, other.code);
    try testing.expectEqualSlices(u32, &.{1}, other.supported.?);
    try testing.expectEqual(Handshake.waiting, hs);

    try testing.expect((try parseRequest(a, "{\"id\":1,\"cmd\":\"hello\",\"protocol\":1}", &hs)) == .request);
    try testing.expectEqual(Handshake.done, hs);
    try testing.expect((try parseRequest(a, "{\"id\":2,\"cmd\":\"info\"}", &hs)) == .request);
}

const test_meta: registry.Metadata = .{ .id = "abcdef", .pid = 9, .kind = .run, .protocol = 1, .temui = "0.1.0", .rom = "/r/a.sfc", .core = "snes9x", .started = 1000, .socket = "/run/abcdef.sock" };
const test_shm: ShmFrame = .{ .frame = 60, .width = 256, .height = 224, .slot = 1, .seq = 12 };

test "every command's reply: its wire form, and back" {
    const spaces = [_]SpaceInfo{.{ .space = "system_ram", .size = 2048 }};
    const cases = [_]struct { Result, []const u8 }{
        .{ .{ .hello = .{ .temui = "0.1.0", .instance = test_meta, .commands = &.{ "hello", "info" } } }, "{\"protocol\":1,\"temui\":\"0.1.0\",\"instance\":{\"version\":1,\"id\":\"abcdef\",\"name\":null,\"pid\":9,\"kind\":\"run\",\"detached\":false,\"frame_limit\":null,\"protocol\":1,\"temui\":\"0.1.0\",\"rom\":\"/r/a.sfc\",\"core\":\"snes9x\",\"system\":null,\"started\":1000,\"socket\":\"/run/abcdef.sock\"},\"commands\":[\"hello\",\"info\"]}" },
        .{ .{ .info = .{
            .id = "abcdef",
            .name = "bot",
            .pid = 9,
            .kind = .run,
            .detached = true,
            .rom = "/r/a.sfc",
            .core = "snes9x",
            .system = "snes",
            .frame = 300,
            .frame_limit = 600,
            .progress = 0.5,
            .paused = false,
            .covered = false,
            .speed = .{ .value = .max },
            .fps = 59.5,
            .uptime = 5,
            .viewers = 1,
            .you_attached = true,
            .persist = null,
            .spaces = &spaces,
            .transports = &.{ "shm", "inline" },
        } }, "{\"id\":\"abcdef\",\"name\":\"bot\",\"pid\":9,\"kind\":\"run\",\"detached\":true,\"rom\":\"/r/a.sfc\",\"core\":\"snes9x\",\"system\":\"snes\",\"frame\":300,\"frame_limit\":600,\"progress\":0.5,\"paused\":false,\"covered\":false,\"speed\":\"max\",\"fps\":59.5,\"uptime\":5,\"viewers\":1,\"you_attached\":true,\"persist\":null,\"spaces\":[{\"space\":\"system_ram\",\"size\":2048}],\"transports\":[\"shm\",\"inline\"]}" },
        .{ .{ .pause = .{ .frame = 1 } }, "{\"frame\":1}" },
        .{ .{ .@"resume" = .{ .frame = 1 } }, "{\"frame\":1}" },
        .{ .{ .step = .{ .frame = 61 } }, "{\"frame\":61}" },
        .{ .{ .set_speed = .{ .speed = .{ .value = .{ .x = 2 } } } }, "{\"speed\":2}" },
        .{ .{ .set_input = .{ .frame = 2 } }, "{\"frame\":2}" },
        .{ .{ .save_state = .{ .path = "/s/slot1.state", .frame = 5 } }, "{\"path\":\"/s/slot1.state\",\"frame\":5}" },
        .{ .{ .load_state = .{ .path = "/s/slot1.state", .frame = 5 } }, "{\"path\":\"/s/slot1.state\",\"frame\":5}" },
        .{ .{ .memory = .{ .spaces = &spaces } }, "{\"spaces\":[{\"space\":\"system_ram\",\"size\":2048}]}" },
        .{ .{ .read_ram = .{ .frame = 3, .data = .{ .bytes = "abcd" } } }, "{\"frame\":3,\"data\":\"YWJjZA==\"}" },
        .{ .{ .write_ram = .{ .frame = 3 } }, "{\"frame\":3}" },
        .{ .{ .grab_frame = .{ .shm = test_shm } }, "{\"transport\":\"shm\",\"frame\":60,\"width\":256,\"height\":224,\"slot\":1,\"seq\":12}" },
        .{ .{ .grab_frame = .{ .@"inline" = .{ .frame = 60, .width = 1, .height = 1, .data = .{ .bytes = "\x01\x02\x03" } } } }, "{\"transport\":\"inline\",\"frame\":60,\"width\":1,\"height\":1,\"data\":\"AQID\"}" },
        .{ .{ .attach = .{ .fps = 60, .viewers = 1 } }, "{\"fps\":60,\"viewers\":1}" },
        .{ .{ .set_viewer_fps = .{ .fps = 10, .viewers = 1 } }, "{\"fps\":10,\"viewers\":1}" },
        .{ .{ .detach = .{ .viewers = 0 } }, "{\"viewers\":0}" },
        .{ .{ .kill = .{ .frame = 99 } }, "{\"frame\":99}" },
    };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var seen: std.EnumSet(Command) = .empty;
    for (cases) |c| {
        seen.insert(c[0]);
        var out: Io.Writer.Allocating = .init(a);
        try writeReply(&out.writer, .{ .string = "r1" }, c[0]);
        try testing.expectEqualStrings(try a.print("{{\"id\":\"r1\",\"ok\":true,\"result\":{s}}}\n", .{c[1]}), out.written());
        const m = try parseMessage(a, out.written());
        try testing.expect(m.reply.id.?.eql(.{ .string = "r1" }));
        switch (c[0]) {
            inline else => |want, t| try testing.expectEqualDeep(want, try parseResult(t, a, m.reply.outcome.ok)),
        }
    }
    try testing.expect(seen.eql(.full));
}

test "every error code: its wire form, and back" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (std.enums.values(ErrorCode)) |code| {
        var out: Io.Writer.Allocating = .init(a);
        try writeError(&out.writer, null, .{ .code = code, .message = "no" });
        try testing.expectEqualStrings(try a.print("{{\"id\":null,\"ok\":false,\"error\":{{\"code\":\"{t}\",\"message\":\"no\"}}}}\n", .{code}), out.written());
        const m = try parseMessage(a, out.written());
        try testing.expectEqual(null, m.reply.id);
        try testing.expectEqual(code, m.reply.outcome.failed.known().?);
    }
    // What some codes add.
    var out: Io.Writer.Allocating = .init(a);
    try writeError(&out.writer, .{ .integer = 4 }, .{ .code = .in_use, .message = "2 watch", .viewers = 2 });
    try writeError(&out.writer, .{ .integer = 5 }, .{ .code = .invalid_state, .message = "paused", .frame = 70 });
    try writeError(&out.writer, .{ .integer = 6 }, .{ .code = .unsupported_protocol, .message = "v", .supported = &.{1} });
    try testing.expectEqualStrings(
        \\{"id":4,"ok":false,"error":{"code":"in_use","message":"2 watch","viewers":2}}
        \\{"id":5,"ok":false,"error":{"code":"invalid_state","message":"paused","frame":70}}
        \\{"id":6,"ok":false,"error":{"code":"unsupported_protocol","message":"v","supported":[1]}}
        \\
    , out.written());
}

test "events: their wire form, and back" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { Event, []const u8 }{
        .{ .{ .frame = test_shm }, "{\"event\":\"frame\",\"transport\":\"shm\",\"frame\":60,\"width\":256,\"height\":224,\"slot\":1,\"seq\":12}\n" },
        .{ .{ .exit = .{ .reason = .frame_limit, .frame = 600 } }, "{\"event\":\"exit\",\"reason\":\"frame_limit\",\"frame\":600}\n" },
        .{ .{ .exit = .{ .reason = .@"error", .frame = 0 } }, "{\"event\":\"exit\",\"reason\":\"error\",\"frame\":0}\n" },
    }) |c| {
        var out: Io.Writer.Allocating = .init(a);
        try writeEvent(&out.writer, c[0]);
        try testing.expectEqualStrings(c[1], out.written());
        try testing.expectEqualDeep(c[0], (try parseMessage(a, out.written())).event);
    }
}

test "a client reads what a newer instance adds" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try parseMessage(a, "{\"id\":1,\"ok\":true,\"later\":1,\"result\":{\"frame\":4,\"more\":[]}}");
    try testing.expectEqual(4, (try parseResult(.pause, a, m.reply.outcome.ok)).frame);
    const e = try parseMessage(a, "{\"id\":1,\"ok\":false,\"error\":{\"code\":\"on_fire\",\"message\":\"m\",\"where\":2}}");
    try testing.expectEqual(null, e.reply.outcome.failed.known());
    try testing.expectEqualStrings("on_fire", e.reply.outcome.failed.code);
    try testing.expectEqualStrings("speed", (try parseMessage(a, "{\"event\":\"speed\",\"speed\":2}")).unknown_event);
    const mem = try parseMessage(a, "{\"id\":1,\"ok\":true,\"result\":{\"spaces\":[{\"space\":\"bus\",\"size\":1}]}}");
    try testing.expectEqualStrings("bus", (try parseResult(.memory, a, mem.reply.outcome.ok)).spaces[0].space);

    for ([_][]const u8{ "", "[]", "{}", "{\"id\":1}", "{\"id\":1,\"ok\":true}", "{\"id\":1,\"ok\":1,\"result\":{}}", "{\"id\":[],\"ok\":true,\"result\":{}}", "{\"event\":1}", "{\"event\":\"exit\"}" }) |line|
        try testing.expectError(error.BadMessage, parseMessage(a, line));
    try testing.expectError(error.BadMessage, parseResult(.pause, a, .{ .string = "x" }));
}

test "requests through the line buffer" {
    const LineBuf = @import("LineBuf.zig");
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const stream = "{\"id\":1,\"cmd\":\"hello\",\"protocol\":1}\n{\"id\":2,\"cmd\":\"step\",\"n\":3}\n{\"id\":3,\"cmd\":\"info\"}\n";
    for ([_]usize{ 1, 7, 40, stream.len }) |chunk| {
        var lines: LineBuf = .init(max_request);
        defer lines.deinit(gpa);
        var hs: Handshake = .waiting;
        var n: i64 = 0;
        var i: usize = 0;
        while (i < stream.len) : (i += chunk) {
            const part = stream[i..@min(i + chunk, stream.len)];
            @memcpy((try lines.space(gpa, part.len))[0..part.len], part);
            lines.filled(part.len);
            while (try lines.next()) |line| {
                n += 1;
                try testing.expectEqual(n, (try parseRequest(arena.allocator(), line, &hs)).request.id.integer);
            }
        }
        try testing.expectEqual(3, n);
    }
}

test "docs/protocol.md has every command, event, error code and button, and its examples parse" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const doc = try Io.Dir.cwd().readFileAlloc(testing.io, @import("test_options").protocol_doc, arena, .limited(1 << 20));

    var requests: std.EnumSet(Command) = .empty;
    var results: std.EnumSet(Command) = .empty;
    var events: std.EnumSet(EventKind) = .empty;
    // The request that the next reply answers.
    var asked: ?Request = null;
    var in_example = false;
    var lines = std.mem.splitScalar(u8, doc, '\n');
    while (lines.next()) |full| {
        const line = std.mem.trimEnd(u8, full, "\r");
        if (std.mem.startsWith(u8, line, "```")) {
            in_example = std.mem.eql(u8, line, "```json");
            asked = null;
            continue;
        }
        if (!in_example) continue;
        errdefer std.debug.print("for: {s}\n", .{line});

        if (std.mem.find(u8, line, "\"cmd\":") != null) {
            asked = switch (try parsed(arena, line)) {
                .request => |r| r,
                // An example of an error.
                .refused => |r| .{ .id = r.id.?, .args = .{ .info = .{} } },
            };
            requests.insert(asked.?.args);
            continue;
        }
        switch (try parseMessage(arena, line)) {
            .unknown_event => return error.UnknownEvent,
            .event => |e| events.insert(e),
            .reply => |r| {
                const q = asked orelse return error.ReplyWithoutRequest;
                try testing.expect(q.id.eql(r.id.?));
                switch (r.outcome) {
                    .failed => |f| try testing.expect(f.known() != null),
                    .ok => |v| switch (@as(Command, q.args)) {
                        inline else => |cmd| {
                            _ = try parseResult(cmd, arena, v);
                            results.insert(cmd);
                        },
                    },
                }
            },
        }
    }
    try testing.expect(requests.eql(.full));
    try testing.expect(results.eql(.full));
    try testing.expect(events.eql(.full));

    inline for (.{ Command, EventKind }) |T| for (@typeInfo(T).@"enum".field_names) |name|
        try expectInDoc(doc, try arena.print("\n### `{s}`", .{name}));
    inline for (.{ ErrorCode, ExitReason }) |T| for (@typeInfo(T).@"enum".field_names) |name|
        try expectInDoc(doc, try arena.print("\n| `{s}` |", .{name}));
    inline for (.{ map.Button, Space, Transport }) |T| for (@typeInfo(T).@"enum".field_names) |name|
        try expectInDoc(doc, try arena.print("`{s}`", .{name}));
}

fn expectInDoc(doc: []const u8, text: []const u8) !void {
    if (std.mem.find(u8, doc, text) != null) return;
    std.debug.print("docs/protocol.md lacks: {s}\n", .{std.mem.trim(u8, text, "\n")});
    return error.Undocumented;
}
