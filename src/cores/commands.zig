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
const clean = @import("../play/text.zig");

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
        try ctx.err.print("temui: '{f}' is not a system (snes, nes, gb, gbc) or a core name ([a-z0-9_], 1-64 characters)\n", .{text.sanitized(name)});
        log.warn("not a system or core name: '{f}'", .{text.sanitized(name)});
        return null;
    };
}

// ---- list ------------------------------------------------------------

/// The longest library version `list` prints, in cells.
const max_version_cells = 32;

const Cell = struct { s: []const u8, cells: usize };

const columns = [_][]const u8{ "core", "systems", "version", "built", "verified", "sha256", "status" };
const Row = [columns.len]Cell;

fn ascii(s: []const u8) Cell {
    return .{ .s = s, .cells = s.len };
}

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
                r[6] = ascii(try std.fmt.allocPrint(arena, "unreadable ({t})", .{err}));
                break :blk r;
            },
        };
        try rows.append(arena, row);
    }

    var widths: [columns.len]usize = @splat(0);
    for (rows.items) |r| for (r, &widths) |c, *w| {
        w.* = @max(w.*, c.cells);
    };
    for (rows.items) |r| {
        for (r, 0..) |c, i| {
            try ctx.out.writeAll(c.s);
            if (i + 1 < r.len) try ctx.out.splatByteAll(' ', widths[i] - c.cells + 2);
        }
        try ctx.out.writeByte('\n');
    }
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
        var version: Writer.Allocating = .init(arena);
        const cells = try clean.writeClean(&version.writer, p.library_version, max_version_cells);
        if (cells > 0) r[2] = .{ .s = version.written(), .cells = cells };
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

// ---- install and update (Steps 9 and 10) -----------------------------

pub fn install(ctx: *const Context, names: []const []const u8, flags: Flags) !u8 {
    _ = names;
    _ = flags;
    try ctx.err.writeAll("temui: core install is not implemented yet\n");
    return 1;
}

pub fn update(ctx: *const Context, names: []const []const u8, flags: Flags) !u8 {
    _ = names;
    _ = flags;
    try ctx.err.writeAll("temui: core update is not implemented yet\n");
    return 1;
}
