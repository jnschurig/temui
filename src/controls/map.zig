//! Game control mappings (item 11): per system, a list of controllers, each
//! mapping RetroPad buttons to keys. Controller N is libretro port N-1.
//!
//! Pure data and edits, shared by the config loader, the controls screen and
//! game mode. A key matches by its unshifted character, Shift ignored, and
//! never with Ctrl, Alt or Super held, so chords such as Ctrl-] or Ctrl-C
//! never leak into the game as `]` or `c`.

const std = @import("std");
const keys = @import("../term/keys.zig");
const catalog = @import("../cores/catalog.zig");

/// RetroPad buttons, numbered as `RETRO_DEVICE_ID_JOYPAD_*` (the index into
/// `host.Buttons`).
pub const Button = enum(u4) {
    b = 0,
    y = 1,
    select = 2,
    start = 3,
    up = 4,
    down = 5,
    left = 6,
    right = 7,
    a = 8,
    x = 9,
    l = 10,
    r = 11,
    l2 = 12,
    r2 = 13,
    l3 = 14,
    r3 = 15,
};

/// The most controllers any system has (`retropad`), and so the most ports.
pub const max_controllers = 8;

/// The systems mappings are kept for. GB and GBC share `gb`; `retropad` is
/// the full RetroPad, for ROMs temui can't place.
pub const System = enum {
    snes,
    nes,
    gb,
    retropad,

    const eight = [_]Button{ .up, .down, .left, .right, .a, .b, .start, .select };
    const twelve = [_]Button{ .up, .down, .left, .right, .a, .b, .x, .y, .l, .r, .start, .select };

    /// The buttons the system has, in display order.
    pub fn buttons(s: System) []const Button {
        return switch (s) {
            .nes, .gb => &eight,
            .snes, .retropad => &twelve,
        };
    }

    pub fn has(s: System, b: Button) bool {
        return std.mem.indexOfScalar(Button, s.buttons(), b) != null;
    }

    /// Controllers without a config: the console's own count.
    pub fn defaultCount(s: System) u8 {
        return switch (s) {
            .snes, .nes => 2,
            .gb, .retropad => 1,
        };
    }

    /// SNES multitap, NES Four Score, SameBoy's link mode, all 8 ports.
    pub fn maxCount(s: System) u8 {
        return switch (s) {
            .snes => 5,
            .nes => 4,
            .gb => 2,
            .retropad => max_controllers,
        };
    }

    pub fn fromCatalog(c: catalog.System) System {
        return switch (c) {
            .snes => .snes,
            .nes => .nes,
            .gb, .gbc => .gb,
        };
    }

    /// The system a game is played as. `--core` (`core_arg`, empty when not
    /// given) wins when it names a system or a catalog core, as it picks the
    /// core; then the ROM's extension; else `retropad` (a core path with an
    /// unknown extension, the test core).
    pub fn forRom(rom: []const u8, core_arg: []const u8) System {
        if (catalog.System.fromName(core_arg)) |c| return fromCatalog(c);
        for (std.enums.values(catalog.System)) |c| {
            for (c.cores()) |name| if (std.mem.eql(u8, name, core_arg)) return fromCatalog(c);
        }
        if (catalog.systemForRom(rom)) |c| return fromCatalog(c);
        return .retropad;
    }

    /// The built-in mapping: controller 1 as `layout` (the buttons the
    /// system has), the rest of the default count unbound.
    pub fn defaults(s: System) Mapping {
        var m: Mapping = .{ .system = s, .len = s.defaultCount() };
        for (layout) |l| if (s.has(l[1])) m.controllers[0].keys.set(l[1], .{ .char = l[0] });
        return m;
    }
};

/// Controller 1's default keys, for every system (each takes the buttons it
/// has). A/B/X/Y form a SNES diamond (X top, Y left, B bottom, A right);
/// the arrows are left unbound.
const layout = [_]struct { u21, Button }{
    .{ 'e', .up },    .{ 's', .left }, .{ 'd', .down }, .{ 'f', .right },
    .{ 'l', .a },     .{ 'k', .b },    .{ 'i', .x },    .{ 'j', .y },
    .{ 'a', .l },     .{ ';', .r },    .{ 'h', .start }, .{ 'g', .select },
};

/// One controller's bindings: at most one key per button. Gamepad inputs
/// (15) get a sibling field.
pub const Controller = struct {
    keys: std.EnumArray(Button, ?keys.Key) = .initFill(null),

    pub fn eql(a: *const Controller, b: *const Controller) bool {
        for (std.enums.values(Button)) |btn| {
            const x = a.keys.get(btn);
            const y = b.keys.get(btn);
            if ((x == null) != (y == null)) return false;
            if (x != null and !x.?.eql(y.?)) return false;
        }
        return true;
    }

    pub fn bound(c: *const Controller) bool {
        for (std.enums.values(Button)) |btn| if (c.keys.get(btn) != null) return true;
        return false;
    }
};

/// A controller and one of its buttons.
pub const Slot = struct {
    /// 0-based: the libretro port.
    port: u8,
    button: Button,
};

/// A system's controllers, 1 to `system.maxCount()`.
pub const Mapping = struct {
    system: System,
    len: u8,
    controllers: [max_controllers]Controller = @splat(.{}),

    pub fn slice(m: *const Mapping) []const Controller {
        return m.controllers[0..m.len];
    }

    /// The button `e` presses, if any. Ignores `e.kind`: the caller decides
    /// what presses, repeats and releases mean.
    pub fn lookup(m: *const Mapping, e: keys.Event) ?Slot {
        if (e.mods.chord()) return null;
        return m.find(e.key);
    }

    /// Where `k` is bound, if anywhere (a letter in either case).
    pub fn find(m: *const Mapping, k: keys.Key) ?Slot {
        const want = normalize(k);
        for (m.slice(), 0..) |*c, port| {
            for (m.system.buttons()) |btn| {
                const have = c.keys.get(btn) orelse continue;
                if (normalize(have).eql(want)) return .{ .port = @intCast(port), .button = btn };
            }
        }
        return null;
    }

    pub fn get(m: *const Mapping, s: Slot) ?keys.Key {
        return m.controllers[s.port].keys.get(s.button);
    }

    /// Binds `k` to `s`, keeping one key to one button: when `k` was bound
    /// elsewhere, that button is left unbound and returned.
    pub fn bind(m: *Mapping, s: Slot, k: keys.Key) ?Slot {
        std.debug.assert(s.port < m.len and m.system.has(s.button));
        const displaced = m.find(k);
        if (displaced) |d| m.clear(d);
        m.controllers[s.port].keys.set(s.button, normalize(k));
        return if (displaced) |d| (if (d.port == s.port and d.button == s.button) null else d) else null;
    }

    pub fn clear(m: *Mapping, s: Slot) void {
        m.controllers[s.port].keys.set(s.button, null);
    }

    pub const AddError = error{AtMaximum};
    pub const RemoveError = error{AtMinimum};

    /// Adds an unbound controller after the last.
    pub fn addController(m: *Mapping) AddError!void {
        if (m.len >= m.system.maxCount()) return error.AtMaximum;
        m.controllers[m.len] = .{};
        m.len += 1;
    }

    pub fn removeLast(m: *Mapping) RemoveError!void {
        if (m.len <= 1) return error.AtMinimum;
        m.len -= 1;
        m.controllers[m.len] = .{};
    }

    pub fn eql(a: *const Mapping, b: *const Mapping) bool {
        if (a.system != b.system or a.len != b.len) return false;
        for (a.slice(), b.slice()) |*x, *y| if (!x.eql(y)) return false;
        return true;
    }
};

/// Every system's mapping: the resolved set game mode and the leader scan
/// read.
pub const Mappings = std.EnumArray(System, Mapping);

/// Every system's built-in mapping.
pub fn defaultMappings() Mappings {
    var all: Mappings = undefined;
    for (std.enums.values(System)) |s| all.set(s, s.defaults());
    return all;
}

/// Keys are compared with ASCII letters lowercased (Caps Lock, or a config
/// that wrote `E`).
fn normalize(k: keys.Key) keys.Key {
    return switch (k) {
        .char => |c| .{ .char = keys.lower(c) },
        .named => k,
    };
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "button numbers match libretro" {
    const c = @import("libretro");
    try testing.expectEqual(c.RETRO_DEVICE_ID_JOYPAD_B, @backingInt(Button.b));
    try testing.expectEqual(c.RETRO_DEVICE_ID_JOYPAD_SELECT, @backingInt(Button.select));
    try testing.expectEqual(c.RETRO_DEVICE_ID_JOYPAD_UP, @backingInt(Button.up));
    try testing.expectEqual(c.RETRO_DEVICE_ID_JOYPAD_A, @backingInt(Button.a));
    try testing.expectEqual(c.RETRO_DEVICE_ID_JOYPAD_R, @backingInt(Button.r));
    try testing.expectEqual(c.RETRO_DEVICE_ID_JOYPAD_R3, @backingInt(Button.r3));
}

test "systems: buttons and counts" {
    try testing.expectEqual(12, System.snes.buttons().len);
    try testing.expectEqual(12, System.retropad.buttons().len);
    try testing.expectEqual(8, System.nes.buttons().len);
    try testing.expectEqual(8, System.gb.buttons().len);
    try testing.expect(!System.nes.has(.x));
    try testing.expect(System.snes.has(.r));
    const counts = [_]struct { System, u8, u8 }{ .{ .snes, 2, 5 }, .{ .nes, 2, 4 }, .{ .gb, 1, 2 }, .{ .retropad, 1, 8 } };
    for (counts) |c| {
        try testing.expectEqual(c[1], c[0].defaultCount());
        try testing.expectEqual(c[2], c[0].maxCount());
        try testing.expectEqual(c[1], c[0].defaults().len);
        try testing.expect(c[0].maxCount() <= max_controllers);
    }
}

test "forRom: --core first, then the extension, else retropad" {
    try testing.expectEqual(System.snes, System.forRom("g.sfc", ""));
    try testing.expectEqual(System.snes, System.forRom("g.SMC", ""));
    try testing.expectEqual(System.nes, System.forRom("g.nes", ""));
    try testing.expectEqual(System.gb, System.forRom("g.gb", ""));
    try testing.expectEqual(System.gb, System.forRom("g.gbc", ""));
    try testing.expectEqual(System.nes, System.forRom("g.sfc", "nes"));
    try testing.expectEqual(System.gb, System.forRom("g.zip", "gbc"));
    try testing.expectEqual(System.gb, System.forRom("g.zip", "sameboy"));
    try testing.expectEqual(System.snes, System.forRom("g.sfc", "./x_libretro.so"));
    try testing.expectEqual(System.retropad, System.forRom("testcore.rom", "./temui_test_libretro.so"));
    try testing.expectEqual(System.retropad, System.forRom("g.zip", "somecore"));
}

test "defaults: controller 1 is item 06's table; the rest unbound" {
    // 06's hardcoded table, which every system's controller 1 keeps.
    const table = [_]struct { u21, Button }{
        .{ 'e', .up },   .{ 's', .left }, .{ 'd', .down }, .{ 'f', .right },
        .{ 'l', .a },    .{ 'k', .b },    .{ 'i', .x },    .{ 'j', .y },
        .{ 'a', .l },    .{ ';', .r },    .{ 'h', .start }, .{ 'g', .select },
    };
    for (std.enums.values(System)) |s| {
        const m = s.defaults();
        for (table) |t| {
            const got = m.controllers[0].keys.get(t[1]);
            if (s.has(t[1])) try testing.expect(got.?.eql(.{ .char = t[0] })) else try testing.expect(got == null);
        }
        for (m.slice()[1..]) |*c| try testing.expect(!c.bound());
        // Never anything on a button the system lacks, nor on L2-R3.
        for (std.enums.values(Button)) |b| if (!s.has(b)) try testing.expect(m.controllers[0].keys.get(b) == null);
    }
}

test "lookup: across controllers; shift and caps match, chords don't" {
    var m = System.snes.defaults();
    _ = m.bind(.{ .port = 1, .button = .a }, .{ .char = 'm' });
    _ = m.bind(.{ .port = 1, .button = .up }, .{ .named = .up });
    _ = m.bind(.{ .port = 1, .button = .b }, .{ .named = .left_shift });
    const s = struct {
        fn at(port: u8, b: Button) ?Slot {
            return .{ .port = port, .button = b };
        }
    }.at;
    try testing.expectEqual(s(0, .up), m.lookup(keys.Event.char('e')));
    try testing.expectEqual(s(0, .up), m.lookup(.{ .key = .{ .char = 'e' }, .shifted = 'E', .mods = .{ .shift = true } }));
    try testing.expectEqual(s(0, .up), m.lookup(keys.Event.char('E')));
    try testing.expectEqual(s(0, .r), m.lookup(keys.Event.char(';')));
    try testing.expectEqual(s(0, .start), m.lookup(.{ .key = .{ .char = 'h' }, .kind = .release }));
    try testing.expectEqual(s(1, .a), m.lookup(keys.Event.char('m')));
    try testing.expectEqual(s(1, .up), m.lookup(keys.Event.named(.up)));
    try testing.expectEqual(s(1, .b), m.lookup(.{ .key = .{ .named = .left_shift }, .mods = .{ .shift = true } }));
    try testing.expectEqual(null, m.lookup(.{ .key = .{ .char = 'e' }, .mods = .{ .ctrl = true } }));
    try testing.expectEqual(null, m.lookup(.{ .key = .{ .char = 'e' }, .mods = .{ .alt = true } }));
    try testing.expectEqual(null, m.lookup(.{ .key = .{ .char = 'e' }, .mods = .{ .super = true } }));
    try testing.expectEqual(null, m.lookup(keys.Event.char(' ')));
    try testing.expectEqual(null, m.lookup(keys.Event.named(.down)));

    // Controllers past the count don't answer, even with stale keys.
    m.controllers[2].keys.set(.a, .{ .char = 'z' });
    try testing.expectEqual(null, m.lookup(keys.Event.char('z')));
}

test "bind keeps one key to one button" {
    var m = System.snes.defaults();
    // `k` is controller 1 B; binding it to controller 2 A moves it.
    try testing.expectEqual(Slot{ .port = 0, .button = .b }, m.bind(.{ .port = 1, .button = .a }, .{ .char = 'k' }).?);
    try testing.expect(m.get(.{ .port = 0, .button = .b }) == null);
    try testing.expect(m.get(.{ .port = 1, .button = .a }).?.eql(.{ .char = 'k' }));
    // Within one controller, and case-insensitively.
    try testing.expectEqual(Slot{ .port = 0, .button = .up }, m.bind(.{ .port = 0, .button = .down }, .{ .char = 'E' }).?);
    try testing.expect(m.get(.{ .port = 0, .button = .down }).?.eql(.{ .char = 'e' }));
    // Rebinding a button to its own key displaces nothing.
    try testing.expectEqual(null, m.bind(.{ .port = 0, .button = .down }, .{ .char = 'e' }));
    // A free key replaces the button's old key, which becomes free.
    try testing.expectEqual(null, m.bind(.{ .port = 0, .button = .down }, .{ .char = 'q' }));
    try testing.expectEqual(null, m.find(.{ .char = 'e' }));

    m.clear(.{ .port = 0, .button = .down });
    try testing.expectEqual(null, m.find(.{ .char = 'q' }));
}

test "add and remove controllers within bounds" {
    var m = System.gb.defaults();
    try testing.expectError(error.AtMinimum, m.removeLast());
    try m.addController();
    try testing.expectEqual(2, m.len);
    try testing.expect(!m.controllers[1].bound());
    try testing.expectError(error.AtMaximum, m.addController());
    _ = m.bind(.{ .port = 1, .button = .a }, .{ .char = 'm' });
    try m.removeLast();
    try testing.expectEqual(1, m.len);
    // A removed controller comes back unbound.
    try m.addController();
    try testing.expect(!m.controllers[1].bound());

    var r = System.retropad.defaults();
    for (1..max_controllers) |_| try r.addController();
    try testing.expectError(error.AtMaximum, r.addController());
}

test "eql" {
    var a = System.snes.defaults();
    var b = System.snes.defaults();
    try testing.expect(a.eql(&b));
    try testing.expect(!a.eql(&System.retropad.defaults()));
    _ = b.bind(.{ .port = 1, .button = .a }, .{ .char = 'm' });
    try testing.expect(!a.eql(&b));
    b.clear(.{ .port = 1, .button = .a });
    try testing.expect(a.eql(&b));
    try a.addController();
    try testing.expect(!a.eql(&b));
}
