const std = @import("std");
const fs_reason = @import("../fs/reason.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Value = union(enum) {
    nil,
    boolean: bool,
    integer: i64,
    float: f64,
    string: []const u8,
    table: []const Entry,
    other: []const u8,

    pub fn typeName(v: Value) []const u8 {
        return switch (v) {
            .nil => "nil",
            .boolean => "boolean",
            .integer, .float => "number",
            .string => "string",
            .table => "table",
            .other => |t| t,
        };
    }

    pub fn eql(a: Value, b: Value) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .nil => true,
            .boolean => |x| x == b.boolean,
            .integer => |x| x == b.integer,
            .float => |x| x == b.float,
            .string => |x| std.mem.eql(u8, x, b.string),
            .other => |x| std.mem.eql(u8, x, b.other),
            .table => |x| {
                if (x.len != b.table.len) return false;
                for (x, b.table) |e, f| if (!e.key.eql(f.key) or !e.value.eql(f.value)) return false;
                return true;
            },
        };
    }

    fn dupe(v: Value, arena: Allocator) Allocator.Error!Value {
        return switch (v) {
            .nil, .boolean, .integer, .float => v,
            .string => |s| .{ .string = try arena.dupe(u8, s) },
            .other => |s| .{ .other = try arena.dupe(u8, s) },
            .table => |from| {
                const to = try arena.alloc(Entry, from.len);
                for (to, from) |*t, e| t.* = .{ .key = try e.key.dupe(arena), .value = try e.value.dupe(arena) };
                return .{ .table = to };
            },
        };
    }

    pub fn get(v: Value, name: []const u8) ?Value {
        if (v != .table) return null;
        for (v.table) |e| {
            if (e.key == .string and std.mem.eql(u8, e.key.string, name)) return e.value;
        }
        return null;
    }
};

pub const Entry = struct {
    key: Value,
    value: Value,
};

pub fn writeString(w: *Io.Writer, s: []const u8) Io.Writer.Error!void {
    try w.writeByte('"');
    for (s) |c| switch (c) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        '\t' => try w.writeAll("\\t"),
        0...8, 11...31, 127 => try w.print("\\{d:0>3}", .{c}),
        else => try w.writeByte(c),
    };
    try w.writeByte('"');
}

pub fn writeKey(w: *Io.Writer, name: []const u8) Io.Writer.Error!void {
    if (isIdentifier(name)) return w.writeAll(name);
    try w.writeByte('[');
    try writeString(w, name);
    try w.writeByte(']');
}

const reserved = [_][]const u8{ "and", "break", "do", "else", "elseif", "end", "false", "for", "function", "global", "goto", "if", "in", "local", "nil", "not", "or", "repeat", "return", "then", "true", "until", "while" };

fn isIdentifier(s: []const u8) bool {
    if (s.len == 0 or std.ascii.isDigit(s[0])) return false;
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    for (reserved) |r| if (std.mem.eql(u8, r, s)) return false;
    return true;
}

pub fn described(v: Value) Described {
    return .{ .v = v };
}

const Described = struct {
    v: Value,

    pub fn format(d: Described, w: *Io.Writer) Io.Writer.Error!void {
        switch (d.v) {
            .nil => try w.writeAll("nil"),
            .boolean => |b| try w.writeAll(if (b) "true" else "false"),
            .integer => |i| try w.print("{d}", .{i}),
            .float => |f| if (std.math.isNan(f)) try w.writeAll("nan") else if (@abs(f) < 1e15) try w.print("{d}", .{f}) else try w.print("{e}", .{f}),
            .string => |s| {
                const max = 40;
                try writeString(w, s[0..@min(s.len, max)]);
                if (s.len > max) try w.writeAll("...");
            },
            .table => try w.writeAll("a table"),
            .other => |t| try w.print("a {s}", .{t}),
        }
    }
};

pub const Options = struct {
    source: []const u8,
    name: []const u8,
    module_dir: ?[]const u8 = null,
    empty_modules: []const []const u8 = &.{},
    budget: Io.Duration = .fromSeconds(1),
    give_up_after: Io.Duration = .fromSeconds(10),

    fn dupe(o: Options, arena: Allocator) Allocator.Error!Options {
        var copy = o;
        copy.source = try arena.dupe(u8, o.source);
        copy.name = try arena.dupe(u8, o.name);
        if (o.module_dir) |d| copy.module_dir = try arena.dupe(u8, d);
        copy.empty_modules = try dupeAll(arena, o.empty_modules);
        return copy;
    }
};

fn dupeAll(arena: Allocator, strings: []const []const u8) Allocator.Error![]const []const u8 {
    const copy = try arena.alloc([]const u8, strings.len);
    for (copy, strings) |*to, s| to.* = try arena.dupe(u8, s);
    return copy;
}

pub const Result = struct {
    output: []const u8,
    required: []const []const u8 = &.{},
    outcome: union(enum) {
        value: Value,
        failed: []const u8,
    },

    fn dupe(r: Result, arena: Allocator) Allocator.Error!Result {
        return .{
            .output = try arena.dupe(u8, r.output),
            .required = try dupeAll(arena, r.required),
            .outcome = switch (r.outcome) {
                .value => |v| .{ .value = try v.dupe(arena) },
                .failed => |m| .{ .failed = try arena.dupe(u8, m) },
            },
        };
    }
};

pub const max_module_bytes = 1024 * 1024;

var stuck_threads: std.atomic.Value(u32) = .init(0);

pub fn hasStuckThread() bool {
    return stuck_threads.load(.acquire) > 0;
}

const Worker = struct {
    io: Io,
    arena: std.heap.ArenaAllocator,
    opts: Options,
    result: error{OutOfMemory}!Result,
    done: Io.Event,

    fn create(io: Io, opts: Options) Allocator.Error!*Worker {
        const w = try std.heap.page_allocator.create(Worker);
        errdefer std.heap.page_allocator.destroy(w);
        w.* = .{ .io = io, .arena = .init(std.heap.page_allocator), .opts = undefined, .result = undefined, .done = .unset };
        errdefer w.arena.deinit();
        w.opts = try opts.dupe(w.arena.allocator());
        return w;
    }

    fn destroy(w: *Worker) void {
        w.arena.deinit();
        std.heap.page_allocator.destroy(w);
    }

    fn work(w: *Worker) void {
        w.result = runHere(w.io, w.arena.allocator(), w.opts);
        w.done.set(w.io);
    }

    fn finishedInTime(w: *Worker) bool {
        w.done.waitTimeout(w.io, .{ .duration = .{ .raw = w.opts.give_up_after, .clock = .awake } }) catch {};
        return w.done.isSet();
    }
};

pub fn run(io: Io, arena: Allocator, opts: Options) error{OutOfMemory}!Result {
    const w: *Worker = try .create(io, opts);
    const thread = std.Thread.spawn(.{}, Worker.work, .{w}) catch |err| {
        w.destroy();
        return .{ .output = "", .outcome = .{ .failed = try arena.print("{s}: cannot start a thread to run it: {t}", .{ opts.name, err }) } };
    };
    if (!w.finishedInTime()) {
        thread.detach();
        _ = stuck_threads.fetchAdd(1, .release);
        return .{ .output = "", .outcome = .{ .failed = try arena.print(
            "{s}: stuck: still running after {d} s (waiting for a command or a file, or a very long loop?)",
            .{ opts.name, opts.give_up_after.toSeconds() },
        ) } };
    }
    thread.join();
    defer w.destroy();
    return (try w.result).dupe(arena);
}

fn runHere(io: Io, arena: Allocator, opts: Options) error{OutOfMemory}!Result {
    var r: Run = .{
        .io = io,
        .arena = arena,
        .module_dir = opts.module_dir,
        .empty_modules = opts.empty_modules,
        .deadline = Io.Timestamp.now(io, .awake).addDuration(opts.budget),
    };
    const name_z = try arena.printSentinel("@{s}", .{opts.name}, 0);
    const cfg: CConfig = .{
        .user = &r,
        .chunk = opts.source.ptr,
        .chunk_len = opts.source.len,
        .chunk_name = name_z,
        .budget_ms = @intCast(std.math.clamp(opts.budget.toMilliseconds(), 0, std.math.maxInt(c_int))),
        .expired = Run.expired,
        .output = Run.output,
        .module = Run.module,
        .event = Run.event,
        .@"error" = Run.failed,
    };
    const status = temui_lua_run(&cfg);
    if (r.oom) return error.OutOfMemory;
    return .{
        .output = r.out.items,
        .required = r.required.items,
        .outcome = switch (status) {
            0 => .{ .value = r.result.? },
            1 => .{ .failed = r.err.? },
            else => return error.OutOfMemory,
        },
    };
}

pub fn version() []const u8 {
    return std.mem.span(temui_lua_version());
}

const Kind = enum(c_int) {
    nil = 0,
    boolean = 1,
    integer = 2,
    float = 3,
    string = 4,
    table_begin = 5,
    table_end = 6,
    other = 7,
    _,
};

const CEvent = extern struct {
    kind: Kind,
    is_key: c_int,
    boolean: c_int,
    integer: c_longlong,
    number: f64,
    str: ?[*]const u8,
    len: usize,
};

const CConfig = extern struct {
    user: *Run,
    chunk: [*]const u8,
    chunk_len: usize,
    chunk_name: [*:0]const u8,
    budget_ms: c_int,
    expired: *const fn (*Run) callconv(.c) c_int,
    output: *const fn (*Run, [*]const u8, usize) callconv(.c) c_int,
    module: *const fn (*Run, [*]const u8, usize, *[*]const u8, *usize, *[*:0]const u8) callconv(.c) c_int,
    event: *const fn (*Run, *const CEvent) callconv(.c) c_int,
    @"error": *const fn (*Run, [*]const u8, usize) callconv(.c) void,
};

extern fn temui_lua_run(cfg: *const CConfig) callconv(.c) c_int;
extern fn temui_lua_version() callconv(.c) [*:0]const u8;

const Run = struct {
    io: Io,
    arena: Allocator,
    module_dir: ?[]const u8,
    empty_modules: []const []const u8,
    deadline: Io.Timestamp,
    out: std.ArrayList(u8) = .empty,
    required: std.ArrayList([]const u8) = .empty,
    stack: std.ArrayList(Frame) = .empty,
    result: ?Value = null,
    err: ?[]const u8 = null,
    oom: bool = false,

    const Frame = struct {
        entries: std.ArrayList(Entry) = .empty,
        key: ?Value = null,
    };

    fn fail(r: *Run) c_int {
        r.oom = true;
        return 1;
    }

    fn expired(r: *Run) callconv(.c) c_int {
        return @intFromBool(Io.Timestamp.now(r.io, .awake).compare(.gte, r.deadline));
    }

    fn output(r: *Run, s: [*]const u8, len: usize) callconv(.c) c_int {
        r.out.appendSlice(r.arena, s[0..len]) catch return r.fail();
        return 0;
    }

    fn failed(r: *Run, s: [*]const u8, len: usize) callconv(.c) void {
        r.err = r.arena.dupe(u8, s[0..len]) catch {
            r.oom = true;
            return;
        };
    }

    fn module(
        r: *Run,
        name_ptr: [*]const u8,
        name_len: usize,
        bytes: *[*]const u8,
        len: *usize,
        chunk_name: *[*:0]const u8,
    ) callconv(.c) c_int {
        const name = name_ptr[0..name_len];
        r.noteRequired(name) catch return r.fail();
        const found = findModule(r, name) catch return r.fail();
        switch (found) {
            .source => |s| {
                bytes.* = s.bytes.ptr;
                len.* = s.bytes.len;
                chunk_name.* = s.name;
                return 0;
            },
            .not_found => |m| {
                bytes.* = m.ptr;
                len.* = m.len;
                return 1;
            },
            .unreadable => |m| {
                bytes.* = m.ptr;
                len.* = m.len;
                return 2;
            },
        }
    }

    fn noteRequired(r: *Run, name: []const u8) Allocator.Error!void {
        for (r.required.items) |n| if (std.mem.eql(u8, n, name)) return;
        try r.required.append(r.arena, try r.arena.dupe(u8, name));
    }

    fn event(r: *Run, ev: *const CEvent) callconv(.c) c_int {
        r.onEvent(ev) catch return r.fail();
        return 0;
    }

    fn onEvent(r: *Run, ev: *const CEvent) !void {
        const v: Value = switch (ev.kind) {
            .nil => .nil,
            .boolean => .{ .boolean = ev.boolean != 0 },
            .integer => .{ .integer = ev.integer },
            .float => .{ .float = ev.number },
            .string => .{ .string = try r.arena.dupe(u8, if (ev.str) |p| p[0..ev.len] else "") },
            .other => .{ .other = try r.arena.dupe(u8, if (ev.str) |p| p[0..ev.len] else "?") },
            .table_begin => {
                try r.stack.append(r.arena, .{});
                return;
            },
            .table_end => blk: {
                const f = r.stack.pop().?;
                std.mem.sort(Entry, f.entries.items, {}, entryLess);
                break :blk .{ .table = f.entries.items };
            },
            _ => unreachable,
        };
        if (ev.is_key != 0) {
            r.stack.items[r.stack.items.len - 1].key = v;
            return;
        }
        if (r.stack.items.len == 0) {
            r.result = v;
            return;
        }
        const top = &r.stack.items[r.stack.items.len - 1];
        try top.entries.append(r.arena, .{ .key = top.key.?, .value = v });
        top.key = null;
    }
};

fn keyRank(v: Value) u8 {
    return switch (v) {
        .integer => 0,
        .float => 1,
        .string => 2,
        .boolean => 3,
        else => 4,
    };
}

fn entryLess(_: void, a: Entry, b: Entry) bool {
    const ra = keyRank(a.key);
    const rb = keyRank(b.key);
    if (ra != rb) return ra < rb;
    return switch (a.key) {
        .integer => |x| x < b.key.integer,
        .float => |x| x < b.key.float,
        .string => |x| std.mem.order(u8, x, b.key.string) == .lt,
        .boolean => |x| !x and b.key.boolean,
        else => std.mem.order(u8, a.key.typeName(), b.key.typeName()) == .lt,
    };
}

const Found = union(enum) {
    source: struct { bytes: []const u8, name: [*:0]const u8 },
    not_found: []const u8,
    unreadable: []const u8,
};

fn findModule(r: *Run, name: []const u8) error{OutOfMemory}!Found {
    const dir = r.module_dir orelse return .{ .not_found = "no module directory" };
    if (!validModuleName(name)) return .{
        .not_found = "not a module name temui can look up (dot-separated names of letters, digits, '_' and '-')",
    };
    const rel = try r.arena.dupe(u8, name);
    std.mem.replaceScalar(u8, rel, '.', '/');
    const candidates = [_][]const u8{
        try r.arena.print("{s}.lua", .{rel}),
        try r.arena.print("{s}/init.lua", .{rel}),
    };
    for (candidates) |c| {
        const native = try r.arena.dupe(u8, c);
        if (Io.Dir.path.sep != '/') std.mem.replaceScalar(u8, native, '/', Io.Dir.path.sep);
        const path = try Io.Dir.path.join(r.arena, &.{ dir, native });
        const bytes = Io.Dir.cwd().readFileAlloc(r.io, path, r.arena, .limited(max_module_bytes)) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => continue,
            error.OutOfMemory => return error.OutOfMemory,
            error.StreamTooLong => return .{ .unreadable = try r.arena.print("{s}: module is larger than {d} KiB", .{ c, max_module_bytes / 1024 }) },
            else => return .{ .unreadable = try r.arena.print("{s}: {s}", .{ c, fs_reason.of(err) }) },
        };
        return .{ .source = .{ .bytes = bytes, .name = try r.arena.printSentinel("@{s}", .{c}, 0) } };
    }
    for (r.empty_modules) |m| if (std.mem.eql(u8, m, name)) return .{ .source = .{
        .bytes = "return {}",
        .name = try r.arena.printSentinel("@{s}", .{candidates[0]}, 0),
    } };
    return .{ .not_found = try r.arena.print("no file '{s}' or '{s}' in the config directory", .{ candidates[0], candidates[1] }) };
}

fn validModuleName(name: []const u8) bool {
    var it = std.mem.splitScalar(u8, name, '.');
    while (it.next()) |part| {
        if (part.len == 0) return false;
        for (part) |c| switch (c) {
            'a'...'z', 'A'...'Z', '0'...'9', '_', '-' => {},
            else => return false,
        };
    }
    return true;
}

const testing = std.testing;

fn runSource(arena: Allocator, source: []const u8) !Result {
    return run(testing.io, arena, .{ .source = source, .name = "config.lua" });
}

fn expectValue(res: Result) !Value {
    return switch (res.outcome) {
        .value => |v| v,
        .failed => |m| {
            std.debug.print("unexpected failure: {s}\n", .{m});
            return error.TestUnexpectedResult;
        },
    };
}

fn expectFailed(res: Result) ![]const u8 {
    return switch (res.outcome) {
        .value => error.TestUnexpectedResult,
        .failed => |m| m,
    };
}

test "writeString and writeKey" {
    var buf: [64]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try writeString(&w, "a\"b\\c\nd\x01é");
    try testing.expectEqualStrings("\"a\\\"b\\\\c\\nd\\001é\"", w.buffered());
    w = .fixed(&buf);
    try writeKey(&w, "wezterm");
    try writeKey(&w, "my term");
    try writeKey(&w, "end");
    try testing.expectEqualStrings("wezterm[\"my term\"][\"end\"]", w.buffered());
}

test "version is 5.5.1" {
    try testing.expectEqualStrings("Lua 5.5.1", version());
}

test "a returned table round-trips" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const v = try expectValue(try runSource(arena.allocator(),
        \\return {
        \\  yes = true, no = false, n = 42, neg = -7, f = 1.5, s = "héllo\0x",
        \\  list = { "a", "b", "c" },
        \\  nested = { inner = { deep = 1 } },
        \\  [10] = "ten", [1] = "one",
        \\}
    ));
    try testing.expect(v == .table);
    try testing.expectEqual(true, v.get("yes").?.boolean);
    try testing.expectEqual(false, v.get("no").?.boolean);
    try testing.expectEqual(@as(i64, 42), v.get("n").?.integer);
    try testing.expectEqual(@as(i64, -7), v.get("neg").?.integer);
    try testing.expectEqual(@as(f64, 1.5), v.get("f").?.float);
    try testing.expectEqualStrings("héllo\x00x", v.get("s").?.string);
    const list = v.get("list").?.table;
    try testing.expectEqual(@as(usize, 3), list.len);
    for (list, [_][]const u8{ "a", "b", "c" }, 1..) |e, want, i| {
        try testing.expectEqual(@as(i64, @intCast(i)), e.key.integer);
        try testing.expectEqualStrings(want, e.value.string);
    }
    try testing.expectEqual(@as(i64, 1), v.get("nested").?.get("inner").?.get("deep").?.integer);
    try testing.expectEqual(@as(i64, 1), v.table[0].key.integer);
    try testing.expectEqual(@as(i64, 10), v.table[1].key.integer);
    try testing.expectEqualStrings("f", v.table[2].key.string);
}

test "integers and floats stay apart" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const v = try expectValue(try runSource(arena.allocator(), "return { a = 2, b = 2.0, c = 2^53 }"));
    try testing.expect(v.get("a").? == .integer);
    try testing.expect(v.get("b").? == .float);
    try testing.expect(v.get("c").? == .float);
}

test "a chunk returning nothing or a scalar" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expect(try expectValue(try runSource(arena.allocator(), "local x = 1")) == .nil);
    try testing.expectEqualStrings("hi", (try expectValue(try runSource(arena.allocator(), "return 'hi'"))).string);
}

test "syntax and runtime errors carry file:line" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const syntax = try expectFailed(try runSource(a, "return {\n  a = ,\n}"));
    try testing.expect(std.mem.startsWith(u8, syntax, "config.lua:2: "));
    const runtime = try expectFailed(try runSource(a, "local t = nil\n\nreturn t.x"));
    try testing.expect(std.mem.startsWith(u8, runtime, "config.lua:3: "));
    try testing.expect(std.mem.find(u8, runtime, "attempt to index") != null);
    const thrown = try expectFailed(try runSource(a, "error('nope')"));
    try testing.expectEqualStrings("config.lua:1: nope", thrown);
    const table_err = try expectFailed(try runSource(a, "error({})"));
    try testing.expectEqualStrings("(error object is a table value)", table_err);
}

test "precompiled chunks are refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const msg = try expectFailed(try runSource(arena.allocator(), "\x1bLua\x55\x00"));
    try testing.expect(std.mem.find(u8, msg, "attempt to load a binary chunk") != null);
}

test "an endless loop stops at the budget" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_][]const u8{
        "while true do end",
        "while true do pcall(function() while true do end end) end",
        "local co = coroutine.create(function() while true do end end)\nwhile true do coroutine.resume(co) end",
        "if debug.sethook then debug.sethook() end\nwhile true do end",
        "local function spin() while true do end end\nwhile true do xpcall(spin, print) end",
        "xpcall(error, function() while true do end end)",
        "xpcall(function() while true do end end, function() while true do end end)",
        "local spin = setmetatable({}, { __close = function() while true do end end })\nwhile true do\n  local co = coroutine.create(function() local x <close> = spin; coroutine.yield() end)\n  coroutine.resume(co)\n  coroutine.close(co)\nend",
        "error(setmetatable({}, { __tostring = function() while true do end end }))",
    };
    for (cases) |src| {
        const res = try run(testing.io, a, .{ .source = src, .name = "config.lua", .budget = .fromMilliseconds(100) });
        const msg = try expectFailed(res);
        try testing.expect(std.mem.startsWith(u8, msg, "config.lua:"));
        try testing.expect(std.mem.find(u8, msg, "100 ms limit") != null);
    }
}

test "xpcall passes arguments on and returns what its handler makes of the error" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const v = try expectValue(try runSource(arena.allocator(),
        \\local function handler(m) return "handled " .. m end
        \\return { { xpcall(error, handler, "x", 0) }, { xpcall(math.max, handler, 1, 3) }, { pcall(xpcall, error) } }
    ));
    const failed = v.table[0].value.table;
    try testing.expectEqual(false, failed[0].value.boolean);
    try testing.expectEqualStrings("handled x", failed[1].value.string);
    const worked = v.table[1].value.table;
    try testing.expectEqual(true, worked[0].value.boolean);
    try testing.expectEqual(3, worked[1].value.integer);
    const no_handler = v.table[2].value.table;
    try testing.expectEqual(false, no_handler[0].value.boolean);
}

test "print, io.write and io.stdout land in the output" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const res = try runSource(arena.allocator(),
        \\print("a", 1, nil, true)
        \\io.write("b", 2, "\n")
        \\io.stdout:write("c\n"):write("d\n")
        \\io.write("e"):write("\n")
        \\io.output():write("f\n")
        \\io.stdout:flush()
        \\warn("w", "x")
        \\warn("@off")
        \\warn("hidden")
        \\return {}
    );
    _ = try expectValue(res);
    try testing.expectEqualStrings("a\t1\tnil\ttrue\nb2\nc\nd\ne\nf\nLua warning: wx\n", res.output);
}

test "functions, userdata and table keys are reported, not crashed on" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const v = try expectValue(try runSource(arena.allocator(),
        \\return { f = print, u = io.stdin, co = coroutine.create(print), [{}] = 1 }
    ));
    try testing.expectEqualStrings("function", v.get("f").?.other);
    try testing.expectEqualStrings("userdata", v.get("u").?.other);
    try testing.expectEqualStrings("thread", v.get("co").?.other);
    try testing.expectEqualStrings("table", v.table[v.table.len - 1].key.other);
}

test "a table that contains itself is an error" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const msg = try expectFailed(try runSource(arena.allocator(), "local t = {}\nt.self = t\nreturn t"));
    try testing.expect(std.mem.find(u8, msg, "nested more than 64 levels") != null);
}

test "require finds sibling modules and nothing else" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "keys.lua", .data = "return { leader = 'space' }" });
    try tmp.dir.createDirPath(testing.io, "theme");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "theme/init.lua", .data = "return 'dark'" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "theme/bad.lua", .data = "return {\n\n x = = 1 }" });
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", a);

    const ok = try run(testing.io, a, .{
        .source = "return { k = require('keys').leader, t = require('theme'), same = require('keys') == require('keys') }",
        .name = "config.lua",
        .module_dir = dir,
    });
    const v = try expectValue(ok);
    try testing.expectEqualStrings("space", v.get("k").?.string);
    try testing.expectEqualStrings("dark", v.get("t").?.string);
    try testing.expectEqual(true, v.get("same").?.boolean);

    const missing = try expectFailed(try run(testing.io, a, .{ .source = "require('nope')", .name = "config.lua", .module_dir = dir }));
    try testing.expect(std.mem.find(u8, missing, "module 'nope' not found") != null);
    try testing.expect(std.mem.find(u8, missing, "nope.lua") != null);

    const bad = try expectFailed(try run(testing.io, a, .{ .source = "require('theme.bad')", .name = "config.lua", .module_dir = dir }));
    try testing.expect(std.mem.startsWith(u8, bad, "theme/bad.lua:3: "));

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "compiled.lua", .data = "\x1bLua\x55\x00" });
    const compiled = try expectFailed(try run(testing.io, a, .{ .source = "require('compiled')", .name = "config.lua", .module_dir = dir }));
    try testing.expect(std.mem.find(u8, compiled, "attempt to load a binary chunk") != null);

    for ([_][]const u8{ "require('..keys')", "require('/etc/passwd')", "require('a\\\\b')" }) |src| {
        const m = try expectFailed(try run(testing.io, a, .{ .source = src, .name = "config.lua", .module_dir = dir }));
        try testing.expect(std.mem.find(u8, m, "not a module name") != null);
    }
    const loadlib = try expectValue(try run(testing.io, a, .{
        .source = "return { loadlib = package.loadlib == nil, cpath = package.cpath, n = #package.searchers }",
        .name = "config.lua",
        .module_dir = dir,
    }));
    try testing.expectEqual(true, loadlib.get("loadlib").?.boolean);
    try testing.expectEqualStrings("", loadlib.get("cpath").?.string);
    try testing.expectEqual(@as(i64, 1), loadlib.get("n").?.integer);
}

test "require: an empty module when its file is missing, and the names asked for" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    const opts: Options = .{
        .source = "local c = require('controls')\nlocal again = require('controls')\nreturn { n = next(c) == nil, same = c == again }",
        .name = "config.lua",
        .module_dir = dir,
        .empty_modules = &.{"controls"},
    };
    const res = try run(testing.io, a, opts);
    const v = try expectValue(res);
    try testing.expectEqual(true, v.get("n").?.boolean);
    try testing.expectEqual(true, v.get("same").?.boolean);
    try testing.expectEqual(1, res.required.len);
    try testing.expectEqualStrings("controls", res.required[0]);

    var plain = opts;
    plain.empty_modules = &.{};
    plain.source = "require('controls')";
    try testing.expect(std.mem.find(u8, try expectFailed(try run(testing.io, a, plain)), "module 'controls' not found") != null);

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "controls.lua", .data = "return { x = 1 }" });
    var with_file = opts;
    with_file.source = "return require('controls')";
    try testing.expectEqual(@as(i64, 1), (try expectValue(try run(testing.io, a, with_file))).get("x").?.integer);

    var other = opts;
    other.source = "require('nope')";
    const failed = try run(testing.io, a, other);
    _ = try expectFailed(failed);
    try testing.expectEqualStrings("nope", failed.required[0]);
}

test "Value.eql" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const v = try expectValue(try runSource(arena.allocator(),
        \\local t = { a = { 1, "x" }, b = true }
        \\return { t, t, { a = { 1, "x" }, b = true }, { a = { 1, "y" }, b = true }, { a = { 1.0, "x" }, b = true }, 0/0 }
    ));
    const l = v.table;
    try testing.expect(l[0].value.eql(l[1].value));
    try testing.expect(l[0].value.eql(l[2].value));
    try testing.expect(!l[0].value.eql(l[3].value));
    try testing.expect(!l[0].value.eql(l[4].value));
    try testing.expect(!l[5].value.eql(l[5].value));
}

test "a config dir with non-ASCII characters and ';' works" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sub = "José; 日本?";
    const name = if (@import("builtin").os.tag == .windows) "José; 日本" else sub;
    try tmp.dir.createDirPath(testing.io, name);
    var d = try tmp.dir.openDir(testing.io, name, .{});
    defer d.close(testing.io);
    const src = "return { m = require('mod').x }";
    try d.writeFile(testing.io, .{ .sub_path = "config.lua", .data = src });
    try d.writeFile(testing.io, .{ .sub_path = "mod.lua", .data = "return { x = 'é' }" });
    const dir = try d.realPathFileAlloc(testing.io, ".", a);
    const bytes = try Io.Dir.cwd().readFileAlloc(testing.io, try Io.Dir.path.join(a, &.{ dir, "config.lua" }), a, .limited(1024));
    const v = try expectValue(try run(testing.io, a, .{ .source = bytes, .name = "config.lua", .module_dir = dir }));
    try testing.expectEqualStrings("é", v.get("m").?.string);
}

test "validModuleName" {
    try testing.expect(validModuleName("keys"));
    try testing.expect(validModuleName("theme.dark-mode_2"));
    try testing.expect(!validModuleName(""));
    try testing.expect(!validModuleName("a..b"));
    try testing.expect(!validModuleName(".a"));
    try testing.expect(!validModuleName("a/b"));
    try testing.expect(!validModuleName("a\\b"));
    try testing.expect(!validModuleName("C:x"));
}
