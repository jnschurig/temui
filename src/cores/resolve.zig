//! Turns `play`/`run`'s `--core` (or, without it, the ROM's extension) into
//! the path of a library to load. A path is used as is (D4's local-path
//! override); a name or system must be installed, and its library must
//! still match its pin. Nothing here downloads.

const std = @import("std");
const Writer = std.Io.Writer;
const catalog = @import("catalog.zig");
const text = @import("text.zig");
const store_mod = @import("store.zig");
const log_mod = @import("../log.zig");
const Store = store_mod.Store;

const log = std.log.scoped(.cores);

/// Where installed cores live, as far as `main` could tell.
pub const Cores = union(enum) {
    dir: Store,
    /// The cores dir doesn't exist yet: nothing is installed.
    none,
    /// No home directory, so there is no cores dir.
    no_home,
};

/// The cores dir at `path` (null: no home directory), as `resolve` takes
/// it: a missing one is `.none`. Close it with `closeCores`.
pub fn openCores(io: std.Io, path: ?[]const u8) std.Io.Dir.OpenError!Cores {
    const p = path orelse return .no_home;
    const dir = std.Io.Dir.cwd().openDir(io, p, .{}) catch |err| switch (err) {
        error.FileNotFound => return .none,
        else => return err,
    };
    return .{ .dir = .{ .io = io, .dir = dir, .path = p, .platform = .native() } };
}

/// The cores dir `resolve` needs for `core_arg`: none for a path, else
/// `openCores(path)`. A failure is printed to `err` as a `temui: ` line,
/// logged, and returned as `error.Reported`.
pub fn openCoresFor(io: std.Io, path: ?[]const u8, core_arg: []const u8, err: *Writer) (error{ Reported, Canceled } || Writer.Error)!Cores {
    if (core_arg.len > 0 and isPath(core_arg)) return .none; // a path needs no cores dir
    return openCores(io, path) catch |e| switch (e) {
        error.Canceled => return error.Canceled,
        else => {
            try cannotOpenCores(err, path.?, e);
            return error.Reported;
        },
    };
}

/// Prints `temui: cannot open the cores directory <path>: <e>` and logs
/// it at err.
pub fn cannotOpenCores(w: *Writer, path: []const u8, e: anyerror) Writer.Error!void {
    try w.print("temui: cannot open the cores directory {s}: {t}\n", .{ path, e });
    log.err("cannot open the cores directory {f}: {t}", .{ text.sanitized(path), e });
}

pub fn closeCores(cores: Cores) void {
    switch (cores) {
        .dir => |s| s.dir.close(s.io),
        .none, .no_home => {},
    }
}

/// A path, not a name: it has a separator or a library extension.
pub fn isPath(arg: []const u8) bool {
    if (std.mem.indexOfAny(u8, arg, "/\\") != null) return true;
    const ext = std.fs.path.extension(arg);
    for ([_][]const u8{ ".so", ".dylib", ".dll" }) |e| if (std.ascii.eqlIgnoreCase(ext, e)) return true;
    return false;
}

/// What `resolveOutcome` found.
pub const Outcome = union(enum) {
    /// The library to load. Caller owns it.
    path: []u8,
    /// Nothing installed for the ROM. The app offers to install `core`.
    not_installed: NotInstalled,
};

pub const NotInstalled = struct {
    /// `--core <name>` as given, or the system's default core. Points into
    /// `core_arg` or static memory.
    core: []const u8,
    /// The system the core was picked for, if any.
    system: ?catalog.System,
};

/// The library to load for `core_arg` (empty when `--core` wasn't given)
/// and `rom`. On failure the reason is printed to `err` as a `temui: ` line
/// and logged, and the result is `error.Reported`. Caller owns the path.
///
/// The hash is checked here, before the library is loaded by path; anyone
/// who can swap the file in between can already write the cores dir.
pub fn resolve(gpa: std.mem.Allocator, cores: Cores, core_arg: []const u8, rom: []const u8, err: *Writer) ![]u8 {
    return switch (try resolveOutcome(gpa, cores, core_arg, rom, err)) {
        .path => |p| p,
        .not_installed => notInstalled(err, if (core_arg.len > 0) core_arg else @tagName(catalog.systemForRom(rom).?)),
    };
}

/// As `resolve`, but a core that isn't installed is an outcome rather than
/// a message, so the app can offer to install it. Every other failure is
/// reported as `resolve` reports it.
pub fn resolveOutcome(gpa: std.mem.Allocator, cores: Cores, core_arg: []const u8, rom: []const u8, err: *Writer) !Outcome {
    if (core_arg.len > 0 and isPath(core_arg)) return .{ .path = try gpa.dupe(u8, core_arg) };

    // The cores to try, in order, and what to install when none is.
    var one: [1][]const u8 = undefined;
    var candidates: []const []const u8 = undefined;
    var missing: NotInstalled = undefined;
    if (core_arg.len > 0) {
        if (catalog.System.fromName(core_arg)) |s| {
            candidates = s.cores();
            missing = .{ .core = s.defaultCore(), .system = s };
        } else if (catalog.validCoreName(core_arg)) {
            one = .{core_arg};
            candidates = &one;
            missing = .{ .core = core_arg, .system = null };
        } else {
            return log_mod.report(.cores, err, "'{f}' is not a core path, a system (" ++ catalog.systems_text ++ ") or a core name (" ++ catalog.core_name_rule ++ ")", .{text.sanitized(core_arg)});
        }
    } else {
        const s = catalog.systemForRom(rom) orelse
            return log_mod.report(.cores, err, "cannot tell the system from the extension of {f} (known: " ++ catalog.rom_extensions_text ++ "); pass --core <name|path>", .{text.sanitized(rom)});
        candidates = s.cores();
        missing = .{ .core = s.defaultCore(), .system = s };
    }
    const label = if (core_arg.len > 0) core_arg else @tagName(missing.system.?);

    const store = switch (cores) {
        .dir => |s| s,
        .none => return .{ .not_installed = missing },
        .no_home => return log_mod.report(.cores, err, "no cores directory (home directory not set); pass --core <path>", .{}),
    };

    for (candidates) |core| {
        const c = store.check(gpa, core) catch |e| switch (e) {
            error.NotInstalled => continue,
            else => return e,
        };
        defer c.deinit();
        const lib_path = try store.libPath(gpa, core);
        errdefer gpa.free(lib_path);
        switch (c.status) {
            .ok => {
                log.info("--core {s}: {s} ({s})", .{ label, core, lib_path });
                return .{ .path = lib_path };
            },
            .modified => return log_mod.report(.cores, err, "{f} was modified since it was pinned (its sha256 no longer matches); run: temui core update {s}", .{ text.sanitized(lib_path), core }),
            .missing => return log_mod.report(.cores, err, "{s} has a pin record but no library at {f}; run: temui core update {s}", .{ core, text.sanitized(lib_path), core }),
            .broken => {
                var pbuf: store_mod.PinNameBuf = undefined;
                const pin_path = try store.pathOf(gpa, Store.pinName(&pbuf, core));
                defer gpa.free(pin_path);
                return log_mod.report(.cores, err, "{s} has a broken pin record ({f}); run: temui core update {s}", .{ core, text.sanitized(pin_path), core });
            },
        }
    }
    return .{ .not_installed = missing };
}

fn notInstalled(err: *Writer, label: []const u8) (error{Reported} || Writer.Error) {
    return log_mod.report(.cores, err, "no core installed for {s}; run: temui core install {s}", .{ label, label });
}

// ---------------------------------------------------------------- tests

const testing = std.testing;
const pin_mod = @import("pin.zig");
const Sha256 = std.crypto.hash.sha2.Sha256;

const Fixture = struct {
    tmp: testing.TmpDir,
    err: Writer.Allocating,

    fn init() Fixture {
        // Refusals log warnings on purpose.
        testing.log_level = .err;
        return .{ .tmp = testing.tmpDir(.{}), .err = .init(testing.allocator) };
    }

    fn deinit(f: *Fixture) void {
        testing.log_level = .warn;
        f.err.deinit();
        f.tmp.cleanup();
    }

    fn store(f: *Fixture) Store {
        return .{ .io = testing.io, .dir = f.tmp.dir, .path = "cores", .platform = .linux_x86_64 };
    }

    fn cores(f: *Fixture) Cores {
        return .{ .dir = f.store() };
    }

    /// Installs `core` with library bytes `lib` and a matching pin.
    fn install(f: *Fixture, core: []const u8, lib: []const u8) !void {
        const s = f.store();
        var lbuf: catalog.LibNameBuf = undefined;
        try s.writeAtomic(s.libName(&lbuf, core), lib);
        var hash: [32]u8 = undefined;
        Sha256.hash(lib, &hash, .{});
        const hex = pin_mod.hexHash(hash);
        var p = pin_mod.testPin(&hex);
        p.core = core;
        try s.writePin(testing.allocator, p);
    }

    fn expectPath(f: *Fixture, want_core: []const u8, core_arg: []const u8, rom: []const u8) !void {
        const got = try resolve(testing.allocator, f.cores(), core_arg, rom, &f.err.writer);
        defer testing.allocator.free(got);
        const want = try f.store().libPath(testing.allocator, want_core);
        defer testing.allocator.free(want);
        try testing.expectEqualStrings(want, got);
        try testing.expectEqualStrings("", f.err.written());
    }

    fn expectRefused(f: *Fixture, cores_: Cores, core_arg: []const u8, rom: []const u8, want: []const u8) !void {
        f.err.clearRetainingCapacity();
        try testing.expectError(error.Reported, resolve(testing.allocator, cores_, core_arg, rom, &f.err.writer));
        try testing.expectEqualStrings(want, f.err.written());
    }
};

test "isPath" {
    for ([_][]const u8{ "c.so", "x/c", "x\\c", "./c", "C.DLL", "a.dylib", "/abs/core_libretro.so" }) |p| try testing.expect(isPath(p));
    for ([_][]const u8{ "snes", "snes9x", "mame2003_plus", "c.sox", "Foo" }) |p| try testing.expect(!isPath(p));
}

test "a path is used as is, with no cores dir and no pin check" {
    var f: Fixture = .init();
    defer f.deinit();
    for ([_]Cores{ .none, .no_home, f.cores() }) |c| {
        const got = try resolve(testing.allocator, c, "x/not_there.so", "g.zip", &f.err.writer);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings("x/not_there.so", got);
    }
}

test "openCoresFor: a path needs no cores dir, and a missing one is none" {
    var f = Fixture.init();
    defer f.deinit();
    try testing.expectEqual(.none, std.meta.activeTag(try openCoresFor(testing.io, "/nonexistent/cores", "./x_libretro.so", &f.err.writer)));
    try testing.expectEqual(.none, std.meta.activeTag(try openCoresFor(testing.io, "/nonexistent/cores", "snes", &f.err.writer)));
    try testing.expectEqual(.no_home, std.meta.activeTag(try openCoresFor(testing.io, null, "", &f.err.writer)));
    try testing.expectEqualStrings("", f.err.written());
}

test "names and systems resolve to installed cores" {
    var f: Fixture = .init();
    defer f.deinit();
    try f.install("snes9x", "snes lib");
    try f.install("nestopia", "nes alt lib");
    try f.install("mgba", "gba lib");
    try f.expectPath("snes9x", "snes9x", "g.zip");
    try f.expectPath("snes9x", "snes", "g.zip");
    // fceumm, nes's default, isn't installed: its alternative is used.
    try f.expectPath("nestopia", "nes", "g.nes");
    // A core outside the built-in map, by name.
    try f.expectPath("mgba", "mgba", "g.gba");
    // The default wins over the alternative once installed.
    try f.install("fceumm", "nes lib");
    try f.expectPath("fceumm", "nes", "g.nes");
}

test "the ROM's extension picks the system" {
    var f: Fixture = .init();
    defer f.deinit();
    try f.install("snes9x", "snes lib");
    try f.install("sameboy", "gb alt lib");
    try f.expectPath("snes9x", "", "roms/Game.SFC");
    try f.expectPath("snes9x", "", "g.smc");
    try f.expectPath("sameboy", "", "g.GBC");
    try f.expectRefused(f.cores(), "", "g.zip", "temui: cannot tell the system from the extension of g.zip (known: .sfc, .smc, .nes, .gb, .gbc); pass --core <name|path>\n");
    try f.expectRefused(f.cores(), "", "g\x1b[2J", "temui: cannot tell the system from the extension of g?[2J (known: .sfc, .smc, .nes, .gb, .gbc); pass --core <name|path>\n");
}

test "not installed" {
    var f: Fixture = .init();
    defer f.deinit();
    const want_snes = "temui: no core installed for snes; run: temui core install snes\n";
    try f.expectRefused(f.cores(), "", "g.sfc", want_snes);
    try f.expectRefused(f.cores(), "snes", "g.zip", want_snes);
    try f.expectRefused(.none, "", "g.sfc", want_snes);
    try f.expectRefused(f.cores(), "nes", "g.nes", "temui: no core installed for nes; run: temui core install nes\n");
    try f.expectRefused(f.cores(), "mgba", "g.gba", "temui: no core installed for mgba; run: temui core install mgba\n");
    try f.expectRefused(.no_home, "snes", "g.sfc", "temui: no cores directory (home directory not set); pass --core <path>\n");
    try f.expectRefused(f.cores(), "Foo\x1b", "g.sfc", "temui: 'Foo?' is not a core path, a system (snes, nes, gb, gbc) or a core name ([a-z0-9_], 1-64 characters)\n");
}

test "resolveOutcome: not installed names the core to install" {
    var f: Fixture = .init();
    defer f.deinit();
    const Case = struct { cores: Cores, arg: []const u8, rom: []const u8, core: []const u8, system: ?catalog.System };
    for ([_]Case{
        .{ .cores = f.cores(), .arg = "", .rom = "g.sfc", .core = "snes9x", .system = .snes },
        .{ .cores = .none, .arg = "", .rom = "g.nes", .core = "fceumm", .system = .nes },
        .{ .cores = f.cores(), .arg = "gbc", .rom = "g.zip", .core = "gambatte", .system = .gbc },
        .{ .cores = f.cores(), .arg = "mgba", .rom = "g.gba", .core = "mgba", .system = null },
    }) |c| {
        const o = try resolveOutcome(testing.allocator, c.cores, c.arg, c.rom, &f.err.writer);
        try testing.expectEqualStrings(c.core, o.not_installed.core);
        try testing.expectEqual(c.system, o.not_installed.system);
    }
    try testing.expectEqualStrings("", f.err.written());

    // Installed, and the other failures, are unchanged.
    try f.install("snes9x", "snes lib");
    const o = try resolveOutcome(testing.allocator, f.cores(), "", "g.sfc", &f.err.writer);
    defer testing.allocator.free(o.path);
    try testing.expectError(error.Reported, resolveOutcome(testing.allocator, .no_home, "", "g.sfc", &f.err.writer));
    try testing.expectError(error.Reported, resolveOutcome(testing.allocator, f.cores(), "", "g.zip", &f.err.writer));
}

test "a modified, missing or broken core is refused with the update hint" {
    var f: Fixture = .init();
    defer f.deinit();
    const s = f.store();
    var lbuf: catalog.LibNameBuf = undefined;

    try f.install("snes9x", "snes lib");
    try s.dir.writeFile(testing.io, .{ .sub_path = s.libName(&lbuf, "snes9x"), .data = "tampered" });
    const lib = try s.libPath(testing.allocator, "snes9x");
    defer testing.allocator.free(lib);
    const modified = try std.fmt.allocPrint(testing.allocator, "temui: {s} was modified since it was pinned (its sha256 no longer matches); run: temui core update snes9x\n", .{lib});
    defer testing.allocator.free(modified);
    try f.expectRefused(f.cores(), "", "g.sfc", modified);

    try s.dir.deleteFile(testing.io, s.libName(&lbuf, "snes9x"));
    const missing = try std.fmt.allocPrint(testing.allocator, "temui: snes9x has a pin record but no library at {s}; run: temui core update snes9x\n", .{lib});
    defer testing.allocator.free(missing);
    try f.expectRefused(f.cores(), "snes9x", "g.sfc", missing);

    // A broken default is refused rather than skipped for the alternative.
    try f.install("nestopia", "nes alt lib");
    try s.dir.writeFile(testing.io, .{ .sub_path = "fceumm.json", .data = "{" });
    const pin_path = try s.pathOf(testing.allocator, "fceumm.json");
    defer testing.allocator.free(pin_path);
    const broken = try std.fmt.allocPrint(testing.allocator, "temui: fceumm has a broken pin record ({s}); run: temui core update fceumm\n", .{pin_path});
    defer testing.allocator.free(broken);
    try f.expectRefused(f.cores(), "nes", "g.nes", broken);
}
