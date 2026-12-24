//! `temui core install|list|update|remove`. Each returns the exit status;
//! results go to `ctx.out`, errors and notes to `ctx.err`, and everything is
//! logged (D13). Strings from a pin record, a core or the network are
//! printed through `text.sanitized`.

const std = @import("std");
const Writer = std.Io.Writer;
const Context = @import("Context.zig");
const catalog = @import("catalog.zig");
const text = @import("text.zig");
const store_mod = @import("store.zig");
const table = @import("../term/table.zig");
const Cell = table.Cell;
const ascii = Cell.ascii;
const Store = store_mod.Store;
const Fetcher = @import("Fetcher.zig");
const extract = @import("extract.zig");
const sig = @import("sig.zig");
const pin_mod = @import("pin.zig");
const host = @import("../libretro/host.zig");
const log_mod = @import("../log.zig");

/// Failures are logged at warn: tests exercise them, and the test runner
/// fails a test that logs an error.
const log = std.log.scoped(.cores);

pub const Flags = struct {
    allow_unsigned: bool = false,
    allow_downgrade: bool = false,
    check: bool = false,
};

/// `name` as a system or core, or null after printing why it's neither.
fn resolveName(ctx: *const Context, name: []const u8) !?catalog.Resolved {
    return catalog.resolveArg(name) catch {
        try ctx.err.print("temui: '{f}' is not a system (" ++ catalog.systems_text ++ ") or a core name (" ++ catalog.core_name_rule ++ ")\n", .{text.sanitized(name)});
        log.warn("not a system or core name: '{f}'", .{text.sanitized(name)});
        return null;
    };
}

// ---- list ------------------------------------------------------------

/// The longest library version `list` prints, in cells.
const max_version_cells = 32;

const columns = [_][]const u8{ "core", "systems", "version", "built", "verified", "sha256", "status" };
const Row = [columns.len]Cell;

/// Every installed core with its status, hashing each library. No network.
pub fn list(ctx: *const Context) !u8 {
    var arena_state: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const names: []const []u8 = if (ctx.store()) |s| try s.list(arena) else &.{};
    if (names.len == 0) {
        try ctx.out.writeAll("No cores installed. To install one: temui core install snes\n");
        return 0;
    }

    var rows: std.ArrayList(Row) = .empty;
    var header: Row = undefined;
    for (&header, columns) |*c, name| c.* = ascii(name);
    try rows.append(arena, header);

    var failed = false;
    const s = ctx.store().?;
    for (names) |core| {
        const row = rowFor(arena, s, core) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // Removed while listing.
            error.NotInstalled => continue,
            else => blk: {
                failed = true;
                log.warn("list: cannot check {s}: {t}", .{ core, err });
                var r: Row = @splat(ascii("-"));
                r[0] = ascii(core);
                r[6] = ascii(try arena.print("unreadable ({t})", .{err}));
                break :blk r;
            },
        };
        try rows.append(arena, row);
    }

    try table.write(ctx.out, columns.len, rows.items);
    return if (failed) 1 else 0;
}

fn rowFor(arena: std.mem.Allocator, s: store_mod.Store, core: []const u8) !Row {
    const c = try s.check(arena, core);
    var r: Row = @splat(ascii("-"));
    r[0] = ascii(core);

    var systems: std.ArrayList(u8) = .empty;
    var it = catalog.systemsFor(core).iterator();
    while (it.next()) |sys| {
        if (systems.items.len > 0) try systems.append(arena, ',');
        try systems.appendSlice(arena, @tagName(sys));
    }
    if (systems.items.len > 0) r[1] = ascii(systems.items);

    if (c.pin) |parsed| {
        const p = parsed.value;
        if (try Cell.clean(arena, p.library_version, max_version_cells)) |version| r[2] = version;
        if (p.build_time) |t| r[3] = ascii(try arena.dupe(u8, &text.dateOf(t)));
        r[4] = ascii(switch (p.verification) {
            .signed => "signed",
            .unsigned => "unsigned",
        });
        r[5] = ascii(try arena.dupe(u8, &text.hexPrefix(p.hash())));
    }
    r[6] = ascii(c.status.label());
    return r;
}

// ---- remove ----------------------------------------------------------

/// Deletes each named core's library and record. A name that isn't
/// installed is an error but doesn't stop the rest.
pub fn remove(ctx: *const Context, names: []const []const u8) !u8 {
    var failed = false;
    for (names) |name| {
        const r = try resolveName(ctx, name) orelse {
            failed = true;
            continue;
        };
        const s = ctx.store() orelse {
            try notInstalled(ctx, r.core);
            failed = true;
            continue;
        };
        s.remove(r.core) catch |err| {
            failed = true;
            switch (err) {
                error.NotInstalled => try notInstalled(ctx, r.core),
                error.InUse => {
                    try ctx.err.print("temui: cannot remove {s}: a running temui is using it\n", .{r.core});
                    log.warn("remove {s}: in use", .{r.core});
                },
                else => {
                    try ctx.err.print("temui: cannot remove {s}: {t}\n", .{ r.core, err });
                    log.warn("remove {s}: {t}", .{ r.core, err });
                },
            }
            continue;
        };
        try ctx.out.print("removed {s}\n", .{r.core});
        log.info("removed {s}", .{r.core});
    }
    return if (failed) 1 else 0;
}

fn notInstalled(ctx: *const Context, core: []const u8) !void {
    try ctx.err.print("temui: {s} is not installed\n", .{core});
    log.warn("{s} is not installed", .{core});
}

// ---- install ---------------------------------------------------------

/// The failure was printed and logged; move on to the next name.
pub const windows_aarch64_msg = "the libretro buildbot publishes no cores for windows-aarch64; download an ARM64 core yourself and pass --core <path>";
pub const macos_note = "macOS cores are not signed by libretro; pinned by hash only";

/// State shared by every name in one `install` or `update` run.
const Run = struct {
    ctx: *const Context,
    store: Store,
    fetcher: *Fetcher,
    flags: Flags,
    unsigned_note_shown: bool = false,
    /// `update --check` found something to update.
    available: bool = false,

    /// Starts a run: refuses windows-aarch64 before any network access, and
    /// sweeps temporary files left by a killed run.
    fn begin(ctx: *const Context) !?Store {
        if (ctx.source.platform.buildbotDir() == null) {
            try ctx.err.print("temui: {s}\n", .{windows_aarch64_msg});
            log.warn("{s}", .{windows_aarch64_msg});
            return null;
        }
        const s = ctx.store() orelse {
            try ctx.err.writeAll("temui: no cores directory\n");
            log.warn("no cores directory", .{});
            return null;
        };
        if (s.sweepTemps(ctx.now(), store_mod.default_temp_max_age)) |n| {
            if (n > 0) log.info("swept {d} stale temporary file(s)", .{n});
        } else |err| log.warn("sweeping temporary files: {t}", .{err});
        return s;
    }

    /// Runs `one` for each name; 1 if any failed.
    fn each(r: *Run, names: []const []const u8, comptime one: fn (*Run, []const u8) anyerror!void) !u8 {
        var failed = false;
        for (names) |name| {
            one(r, name) catch |err| {
                failed = true;
                switch (err) {
                    error.Reported => {},
                    error.OutOfMemory, error.WriteFailed, error.Canceled => return err,
                    else => {
                        try r.ctx.err.print("temui: {f}: {t}\n", .{ text.sanitized(name), err });
                        log.warn("{f}: {t}", .{ text.sanitized(name), err });
                    },
                }
            };
            // Keep the lines in order on a terminal: a name's notes and
            // errors come before its result line.
            try r.ctx.err.flush();
            try r.ctx.out.flush();
        }
        return if (failed) 1 else 0;
    }
};

/// A downloaded, verified and probed library, still under its temporary
/// name until `commit` moves it into place; `deinit` deletes it otherwise.
const Fetched = struct {
    lib: store_mod.Temp,
    committed: bool = false,
    hash: [32]u8,
    build_time: ?u64,
    /// Null when unsigned.
    key_id: ?[8]u8,
    info: host.ProbeInfo,
    url: []u8,

    fn deinit(f: *Fetched, gpa: std.mem.Allocator) void {
        if (!f.committed) f.lib.discard();
        f.info.deinit(gpa);
        gpa.free(f.url);
    }
};

/// Downloads `core`'s zip, extracts the library to a temporary file,
/// verifies its signature where the platform is signed, and runs the
/// post-install check. Every failure is reported and leaves no files.
fn fetchCore(r: *Run, core: []const u8, system: ?catalog.System) !Fetched {
    const ctx = r.ctx;
    const gpa = ctx.gpa;
    var lbuf: catalog.LibNameBuf = undefined;
    const lib_name = r.store.libName(&lbuf, core);
    const dir = ctx.source.platform.buildbotDir().?;
    const zip_url = try gpa.print("{s}/{s}/latest/{s}.zip", .{ ctx.source.base_url, dir, lib_name });
    errdefer gpa.free(zip_url);

    var zip = try download(r, core, system, lib_name, zip_url);
    defer zip.file.discard();
    try checkCanceled(ctx);

    var lib = try extractLib(r, core, lib_name, zip_url, zip);
    errdefer lib.file.discard();
    try checkCanceled(ctx);

    const trusted = try trust(r, core, lib_name, lib, zip.last_modified);
    try checkCanceled(ctx);

    const info = try probe(r, core, trusted);
    return .{
        .lib = trusted.file,
        .hash = trusted.sha256,
        .build_time = trusted.build_time,
        .key_id = trusted.key_id,
        .info = info,
        .url = zip_url,
    };
}

const Zip = struct {
    file: store_mod.Temp,
    last_modified: ?u64,
};

const UntrustedLib = struct {
    file: store_mod.Temp,
    sha256: [32]u8,
};

const TrustedLib = struct {
    file: store_mod.Temp,
    sha256: [32]u8,
    build_time: ?u64,
    key_id: ?[8]u8,
};

fn download(r: *Run, core: []const u8, system: ?catalog.System, lib_name: []const u8, url: []const u8) !Zip {
    const ctx = r.ctx;
    var name_buf: [@sizeOf(catalog.LibNameBuf) + ".zip".len]u8 = undefined;
    const zip_name = std.mem.print(&name_buf, "{s}.zip", .{lib_name}) catch unreachable;
    var file = try r.store.createTemp(zip_name);
    errdefer file.discard();
    log.info("downloading {f}", .{text.redacted(url)});

    var wbuf: [64 * 1024]u8 = undefined;
    var fw = file.file.writer(ctx.io, &wbuf);
    var diag: Fetcher.Diagnostic = .{};
    const progress: ?Fetcher.Progress = if (ctx.counters) |c|
        .{ .counters = c }
    else if (ctx.stderr_tty)
        .{ .line = .{ .out = ctx.err, .label = zip_name } }
    else
        null;
    const res = r.fetcher.get(url, &fw.interface, ctx.source.limits.zip_bytes, progress, &diag) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => return err,
        error.SinkFailed => return fw.err orelse err,
        else => return log_mod.report(.cores, ctx.err, "{s}: {s}", .{ core, diag.message() }),
    };
    if (res.status == .not_found) {
        const alt: ?[]const u8 = if (system) |sys| sys.alternative() else null;
        if (alt != null and !std.mem.eql(u8, alt.?, core))
            return log_mod.report(.cores, ctx.err, "{s} is not available for {s} on the buildbot; try: temui core install {s}", .{ core, ctx.source.platform.name(), alt.? });
        return log_mod.report(.cores, ctx.err, "{s} is not available for {s} on the buildbot", .{ core, ctx.source.platform.name() });
    }
    fw.interface.flush() catch return fw.err.?;
    try file.close();
    return .{ .file = file, .last_modified = res.last_modified };
}

fn extractLib(r: *Run, core: []const u8, lib_name: []const u8, zip_url: []const u8, zip: Zip) !UntrustedLib {
    const ctx = r.ctx;
    var file = try r.store.createTemp(lib_name);
    errdefer file.discard();
    const zip_file = try r.store.dir.openFile(ctx.io, zip.file.name(), .{});
    defer zip_file.close(ctx.io);
    var rbuf: [16 * 1024]u8 = undefined;
    var zr = zip_file.reader(ctx.io, &rbuf);
    var wbuf: [64 * 1024]u8 = undefined;
    var lw = file.file.writer(ctx.io, &wbuf);
    const ex = extract.extractEntry(&zr, lib_name, &lw.interface, ctx.source.limits.lib_bytes) catch |err| switch (err) {
        error.Canceled => return err,
        error.WriteFailed => return lw.err orelse err,
        error.EntryMissing => return log_mod.report(.cores, ctx.err, "{s}: {f} has no {s}", .{ core, text.redacted(zip_url), lib_name }),
        error.TooLarge => return log_mod.report(.cores, ctx.err, "{s}: {s} in {f} is larger than {d} bytes; refusing", .{ core, lib_name, text.redacted(zip_url), ctx.source.limits.lib_bytes }),
        else => return log_mod.report(.cores, ctx.err, "{s}: {f} is not a usable zip archive ({t})", .{ core, text.redacted(zip_url), err }),
    };
    log.info("extracted {s}: {d} bytes, sha256 {s}", .{ lib_name, ex.size, &pin_mod.hexHash(ex.sha256) });
    try file.close();
    return .{ .file = file, .sha256 = ex.sha256 };
}

fn trust(r: *Run, core: []const u8, lib_name: []const u8, lib: UntrustedLib, last_modified: ?u64) !TrustedLib {
    const ctx = r.ctx;
    const unsigned: TrustedLib = .{ .file = lib.file, .sha256 = lib.sha256, .build_time = last_modified, .key_id = null };
    if (!ctx.source.platform.signed()) {
        if (!r.unsigned_note_shown) {
            r.unsigned_note_shown = true;
            try ctx.err.print("temui: note: {s}\n", .{macos_note});
            log.info("{s}", .{macos_note});
        }
        return unsigned;
    }
    var sig_buf: [max_sig_bytes]u8 = undefined;
    const v = try fetchSig(r, core, lib_name, &sig_buf) orelse return unsigned;
    try verifySig(ctx, core, lib_name, v, lib.sha256);
    return .{ .file = lib.file, .sha256 = lib.sha256, .build_time = v.build_time, .key_id = v.key_id };
}

fn probe(r: *Run, core: []const u8, lib: TrustedLib) !host.ProbeInfo {
    const ctx = r.ctx;
    const path = try r.store.pathOf(ctx.gpa, lib.file.name());
    defer ctx.gpa.free(path);
    var diag: host.Diagnostic = .{};
    const info = host.probe(ctx.gpa, ctx.io, path, &diag) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return log_mod.report(.cores, ctx.err, "{s}: the post-install check failed: {s}", .{ core, diag.message() }),
    };
    log.info("{s}: probed {f} {f}", .{ core, text.sanitized(info.library_name), text.sanitized(info.library_version) });
    return info;
}

/// `Canceled` once `ctx.source.fetch.cancel` is set (install on launch), between
/// the stages a download already checks within.
fn checkCanceled(ctx: *const Context) error{Canceled}!void {
    const c = ctx.source.fetch.cancel orelse return;
    if (c.load(.acquire)) {
        log.info("install canceled", .{});
        return error.Canceled;
    }
}

/// Verifies `v` against the library's hash, reporting each failure kind.
fn verifySig(ctx: *const Context, core: []const u8, lib_name: []const u8, v: sig.Sig, lib_hash: [32]u8) !void {
    sig.verify(v, lib_name, lib_hash, ctx.source.keys) catch |err| return switch (err) {
        error.Malformed => unreachable, // parse checked it
        error.UnknownKey => log_mod.report(.cores, ctx.err, "{s}: {s}.sig is signed with an unknown key {s}; refusing", .{ core, lib_name, &std.fmt.bytesToHex(v.key_id, .lower) }),
        error.BadSignature => log_mod.report(.cores, ctx.err, "{s}: {s}.sig does not verify (bad signature); refusing", .{ core, lib_name }),
        error.WrongName => log_mod.report(.cores, ctx.err, "{s}: {s}.sig signs {f}, not {s}; refusing", .{ core, lib_name, text.sanitized(v.name), lib_name }),
        error.Modified => log_mod.report(.cores, ctx.err, "{s}: {s} does not match its signature (sha256 {s}, signed {s}); refusing", .{
            core, lib_name, &text.hexPrefix(lib_hash), &text.hexPrefix(v.hash),
        }),
    };
    log.info("{s}: signature verified (key {s})", .{ core, &std.fmt.bytesToHex(v.key_id, .lower) });
}

/// A `.sig` is 139 bytes for snes9x; the format allows at most 376.
const max_sig_bytes = 4096;

/// The parsed `.sig` (its slices point into `buf`), or null when the
/// buildbot has none and `--allow-unsigned` was given. A missing `.sig`
/// without the flag, a network error or a malformed file is reported.
fn fetchSig(r: *Run, core: []const u8, lib_name: []const u8, buf: *[max_sig_bytes]u8) !?sig.Sig {
    const ctx = r.ctx;
    const url = try ctx.gpa.print("{s}/{s}/latest/{s}.sig", .{ ctx.source.base_url, ctx.source.platform.buildbotDir().?, lib_name });
    defer ctx.gpa.free(url);
    var out: Writer = .fixed(buf);
    var diag: Fetcher.Diagnostic = .{};
    const res = r.fetcher.get(url, &out, @min(ctx.source.limits.sig_bytes, buf.len), null, &diag) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => return err,
        else => return log_mod.report(.cores, ctx.err, "{s}: {s}", .{ core, diag.message() }),
    };
    if (res.status == .not_found) {
        if (!r.flags.allow_unsigned)
            return log_mod.report(.cores, ctx.err, "{s}: the buildbot publishes no signature for {s} ({f}); refusing (use --allow-unsigned to install it unsigned)", .{ core, lib_name, text.redacted(url) });
        log.info("{s}: no signature; installing unsigned (--allow-unsigned)", .{core});
        return null;
    }
    return sig.parse(out.buffered()) catch
        return log_mod.report(.cores, ctx.err, "{s}: {f} is malformed; refusing", .{ core, text.redacted(url) });
}

pub fn install(ctx: *const Context, names: []const []const u8, flags: Flags) !u8 {
    // `install`, `update` and `installLaunchInner` each set up the run by
    // hand: a `Fetcher` must not move, so no shared constructor can return
    // one.
    const s = try Run.begin(ctx) orelse return 1;
    var fetcher: Fetcher = undefined;
    try fetcher.init(ctx.gpa, ctx.io, ctx.source.fetch);
    defer fetcher.deinit();
    var r: Run = .{ .ctx = ctx, .store = s, .fetcher = &fetcher, .flags = flags };
    return r.each(names, installOne);
}

/// Install on launch (the TUI): installs `core`, which `resolve` found
/// missing, for `system`. One core, never `--allow-unsigned`. Set
/// `ctx.source.fetch.cancel` to stop it between reads and stages (`Canceled`,
/// leaving no files) and `ctx.counters` to follow the download. Every other
/// failure is printed to `ctx.err` as a `temui: ` line, logged, and
/// returned as `Reported`; the result line goes to `ctx.out`.
pub fn installForLaunch(ctx: *const Context, core: []const u8, system: ?catalog.System) (error{ Reported, Canceled, OutOfMemory } || Writer.Error)!void {
    installLaunchInner(ctx, core, system) catch |err| switch (err) {
        error.Reported, error.Canceled, error.OutOfMemory, error.WriteFailed => |e| return e,
        else => return log_mod.report(.cores, ctx.err, "{s}: {t}", .{ core, err }),
    };
}

fn installLaunchInner(ctx: *const Context, core: []const u8, system: ?catalog.System) anyerror!void {
    // Set up by hand, as in `install`.
    const s = try Run.begin(ctx) orelse return error.Reported;
    var fetcher: Fetcher = undefined;
    try fetcher.init(ctx.gpa, ctx.io, ctx.source.fetch);
    defer fetcher.deinit();
    var r: Run = .{ .ctx = ctx, .store = s, .fetcher = &fetcher, .flags = .{} };
    var f = try fetchCore(&r, core, system);
    defer f.deinit(ctx.gpa);
    try checkCanceled(ctx);
    try commit(&r, core, &f);
    try printInstalled(ctx.out, "installed", core, f.info, f.build_time, f.key_id, f.hash);
    log.info("installed {s} on launch", .{core});
}

fn installOne(r: *Run, name: []const u8) anyerror!void {
    const ctx = r.ctx;
    const res = try resolveName(ctx, name) orelse return error.Reported;
    const core = res.core;

    if (r.store.check(ctx.gpa, core)) |c| {
        defer c.deinit();
        switch (c.status) {
            .ok => {
                const p = c.pin.?.value;
                try ctx.out.print("{s} is already installed ({f})\n", .{ core, builtSummary(p.build_time, p.verification == .signed) });
                log.info("{s} is already installed", .{core});
                return;
            },
            .modified => return log_mod.report(.cores, ctx.err, "{s} was modified since it was pinned (its sha256 no longer matches); run: temui core update {s}", .{ core, core }),
            .missing => return log_mod.report(.cores, ctx.err, "{s} has a pin record but no library; run: temui core update {s}", .{ core, core }),
            .broken => return log_mod.report(.cores, ctx.err, "{s} has a broken pin record; run: temui core update {s} (or temui core remove {s})", .{ core, core, core }),
        }
    } else |err| switch (err) {
        error.NotInstalled => {},
        else => return err,
    }

    var f = try fetchCore(r, core, res.system);
    defer f.deinit(ctx.gpa);
    try commit(r, core, &f);
    try printInstalled(ctx.out, "installed", core, f.info, f.build_time, f.key_id, f.hash);
}

/// Renames the library into place, then writes the pin.
///
/// A crash between the two leaves one of two states, and both recover: a
/// new library with no record is an orphan that the next install
/// overwrites; a new library beside the old record reads as `modified`,
/// which `core update` repairs.
fn commit(r: *Run, core: []const u8, f: *Fetched) !void {
    const ctx = r.ctx;
    f.lib.commit() catch |err| return switch (err) {
        error.InUse => log_mod.report(.cores, ctx.err, "cannot replace {s}: a running temui is using {s}", .{ core, core }),
        else => err,
    };
    f.committed = true;
    var key_hex: [16]u8 = undefined;
    const verification: pin_mod.Verification = if (f.key_id) |k| v: {
        key_hex = std.fmt.bytesToHex(k, .lower);
        break :v .{ .signed = &key_hex };
    } else .unsigned;
    const hash_hex = pin_mod.hexHash(f.hash);
    try r.store.writePin(ctx.gpa, .{
        .core = core,
        .source_url = f.url,
        .downloaded_at = @intCast(@max(0, ctx.now().toSeconds())),
        .build_time = f.build_time,
        .sha256 = &hash_hex,
        .verification = verification,
        .library_name = f.info.library_name,
        .library_version = f.info.library_version,
    });
    log.info("{s}: pinned sha256 {s}", .{ core, &hash_hex });
}

/// `built 2026-11-27`, or `build date unknown`.
const BuiltOnly = struct {
    t: ?u64,
    pub fn format(b: BuiltOnly, w: *Writer) Writer.Error!void {
        if (b.t) |t| try w.print("built {s}", .{&text.dateOf(t)}) else try w.writeAll("build date unknown");
    }
};

fn builtOnly(t: ?u64) BuiltOnly {
    return .{ .t = t };
}

/// `built 2026-11-27, signed`, or `build date unknown, unsigned`.
const BuiltSummary = struct {
    build_time: ?u64,
    signed: bool,

    pub fn format(b: BuiltSummary, w: *Writer) Writer.Error!void {
        try w.print("{f}{s}", .{ builtOnly(b.build_time), if (b.signed) ", signed" else ", unsigned" });
    }
};

fn builtSummary(build_time: ?u64, signed: bool) BuiltSummary {
    return .{ .build_time = build_time, .signed = signed };
}

/// `installed snes9x: Snes9x 1.63, built 2026-11-27, signed (key d28989b6…), sha256 3fa1c2d4e5f6`.
/// The core's strings are sanitized.
pub fn printInstalled(w: *Writer, verb: []const u8, core: []const u8, info: host.ProbeInfo, build_time: ?u64, key_id: ?[8]u8, hash: [32]u8) !void {
    try w.print("{s} {s}: {f} {f}, {f}, ", .{ verb, core, text.sanitized(info.library_name), text.sanitized(info.library_version), builtOnly(build_time) });
    if (key_id) |k| {
        try w.print("signed (key {s}…)", .{std.fmt.bytesToHex(k, .lower)[0..8]});
    } else try w.writeAll("unsigned");
    try w.print(", sha256 {s}\n", .{&text.hexPrefix(hash)});
}

// ---- update ----------------------------------------------------------

/// Replaces pinned cores with the buildbot's latest. No names means every
/// installed core. With `--check` nothing is replaced, and the status is 10
/// when an update is available (1 still wins if any core failed).
pub fn update(ctx: *const Context, names: []const []const u8, flags: Flags) !u8 {
    const s = try Run.begin(ctx) orelse return 1;
    var arena_state: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer arena_state.deinit();
    const targets: []const []const u8 = if (names.len > 0) names else try s.list(arena_state.allocator());
    if (targets.len == 0) {
        try ctx.out.writeAll("No cores installed. To install one: temui core install snes\n");
        return 0;
    }
    // Set up by hand, as in `install`, after the targets are listed.
    var fetcher: Fetcher = undefined;
    try fetcher.init(ctx.gpa, ctx.io, ctx.source.fetch);
    defer fetcher.deinit();
    var r: Run = .{ .ctx = ctx, .store = s, .fetcher = &fetcher, .flags = flags };
    const code = try r.each(targets, updateOne);
    if (code != 0) return code;
    return if (r.available) 10 else 0;
}

fn updateOne(r: *Run, name: []const u8) anyerror!void {
    const ctx = r.ctx;
    const gpa = ctx.gpa;
    const res = try resolveName(ctx, name) orelse return error.Reported;
    const core = res.core;
    const c = r.store.check(gpa, core) catch |err| switch (err) {
        error.NotInstalled => return log_mod.report(.cores, ctx.err, "{s} is not installed; run: temui core install {s}", .{ core, core }),
        else => return err,
    };
    defer c.deinit();
    const old: ?pin_mod.Pin = if (c.pin) |p| p.value else null;

    if (r.flags.check) {
        if (c.status != .ok) {
            try ctx.out.print("{s}: {s}; temui core update {s} would reinstall it\n", .{ core, c.status.label(), core });
            r.available = true;
            return;
        }
        // Where the pin was signed, the `.sig` alone says whether there is
        // something new.
        if (ctx.source.platform.signed() and old.?.verification == .signed) {
            if (try checkBySig(r, core, old.?)) return;
        }
    }

    var f = try fetchCore(r, core, res.system);
    defer f.deinit(gpa);
    if (c.status == .ok and std.mem.eql(u8, &f.hash, &old.?.hash())) {
        try ctx.out.print("{s} is up to date ({f})\n", .{ core, builtOnly(f.build_time) });
        log.info("{s} is up to date", .{core});
        return;
    }
    if (old) |p| if (f.key_id != null) try refuseDowngrade(r, core, p, f.build_time);

    const t: Transition = .{ .old = old, .status = c.status, .new_time = f.build_time, .new_hash = f.hash };
    if (r.flags.check) {
        try ctx.out.print("{s}: update available: {f}\n", .{ core, t });
        r.available = true;
        return;
    }
    try commit(r, core, &f);
    try ctx.out.print("updated {s}: {f}\n", .{ core, t });
    log.info("updated {s}: {f}", .{ core, t });
}

/// `update --check` from the `.sig` alone: verifies it and compares its
/// hash and build time with the pin. False when the buildbot has no `.sig`
/// and `--allow-unsigned` was given, so the caller downloads instead.
fn checkBySig(r: *Run, core: []const u8, old: pin_mod.Pin) !bool {
    const ctx = r.ctx;
    var lbuf: catalog.LibNameBuf = undefined;
    const lib_name = r.store.libName(&lbuf, core);
    var sig_buf: [max_sig_bytes]u8 = undefined;
    const v = try fetchSig(r, core, lib_name, &sig_buf) orelse return false;
    // There is no new library to hash: check the signature and name only.
    try verifySig(ctx, core, lib_name, v, v.hash);
    if (std.mem.eql(u8, &v.hash, &old.hash())) {
        try ctx.out.print("{s} is up to date ({f})\n", .{ core, builtOnly(v.build_time) });
        return true;
    }
    try refuseDowngrade(r, core, old, v.build_time);
    const t: Transition = .{ .old = old, .status = .ok, .new_time = v.build_time, .new_hash = v.hash };
    try ctx.out.print("{s}: update available: {f}\n", .{ core, t });
    r.available = true;
    return true;
}

/// Refuses a signed build older than the pinned one, unless
/// `--allow-downgrade`. A pin without a build time can't be compared.
fn refuseDowngrade(r: *Run, core: []const u8, old: pin_mod.Pin, new_time: ?u64) !void {
    if (r.flags.allow_downgrade) return;
    const pinned = old.build_time orelse return;
    const offered = new_time orelse return;
    if (offered >= pinned) return;
    return log_mod.report(.cores, r.ctx.err, "{s}: buildbot offers {s}, older than pinned {s}; refusing (use --allow-downgrade)", .{
        core, &text.dateOf(offered), &text.dateOf(pinned),
    });
}

/// `2026-11-20 3fa1c2d4e5f6 → 2026-11-27 8bb521a0b1c2`, naming a repair.
const Transition = struct {
    old: ?pin_mod.Pin,
    status: store_mod.Status,
    new_time: ?u64,
    new_hash: [32]u8,

    pub fn format(t: Transition, w: *Writer) Writer.Error!void {
        if (t.old) |p| {
            try side(w, p.build_time, p.hash());
        } else try w.writeAll("broken record");
        try w.writeAll(" \u{2192} ");
        try side(w, t.new_time, t.new_hash);
        switch (t.status) {
            .modified => try w.writeAll(" (replaces a modified library)"),
            .missing => try w.writeAll(" (replaces a missing library)"),
            .ok, .broken => {},
        }
    }

    fn side(w: *Writer, time: ?u64, hash: [32]u8) Writer.Error!void {
        if (time) |x| try w.writeAll(&text.dateOf(x)) else try w.writeAll("unknown");
        try w.print(" {s}", .{&text.hexPrefix(hash)});
    }
};
