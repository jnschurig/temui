pub const Id = enum { save_ram, system_ram, video_ram };

pub const Descriptor = struct {
    flags: u64 = 0,
    null_ptr: bool = false,
    in: ?struct { id: Id, at: usize } = null,
    offset: usize = 0,
    start: usize,
    select: u64 = 0,
    disconnect: usize = 0,
    len: usize,
    name: ?[:0]const u8 = null,
};

pub const Core = struct {
    save_ram: usize = 0,
    system_ram: usize,
    video_ram: usize = 0,
    descriptors: []const Descriptor,
};

pub const gambatte_gb: Core = .{
    .save_ram = 0x8000,
    .system_ram = 0x2000,
    .descriptors = &.{
        .{ .flags = 4, .in = .{ .id = .system_ram, .at = 0 }, .start = 0xc000, .len = 0x1000 },
        .{ .flags = 4, .in = .{ .id = .system_ram, .at = 0x1000 }, .start = 0xd000, .len = 0x1000 },
        .{ .flags = 4, .start = 0xff80, .len = 0x80 },
        .{ .start = 0x8000, .len = 0x2000 },
        .{ .start = 0xfe00, .select = 0xffffffe0, .len = 0xa0 },
        .{ .flags = 1, .start = 0, .len = 0x4000 },
        .{ .flags = 1, .start = 0x4000, .len = 0x4000 },
        .{ .offset = 0x100, .start = 0xff00, .len = 0x80 },
        .{ .in = .{ .id = .save_ram, .at = 0 }, .start = 0xa000, .select = 0xffffffffffffe000, .len = 0x8000 },
    },
};

pub const gambatte_gbc: Core = .{
    .save_ram = 0x8000,
    .system_ram = 0x8000,
    .descriptors = &.{
        .{ .flags = 4, .in = .{ .id = .system_ram, .at = 0 }, .start = 0xc000, .len = 0x1000 },
        .{ .flags = 4, .in = .{ .id = .system_ram, .at = 0x1000 }, .start = 0xd000, .len = 0x1000 },
        .{ .flags = 4, .start = 0xff80, .len = 0x80 },
        .{ .start = 0x8000, .len = 0x2000 },
        .{ .start = 0xfe00, .select = 0xffffffe0, .len = 0xa0 },
        .{ .flags = 1, .start = 0, .len = 0x4000 },
        .{ .flags = 1, .start = 0x4000, .len = 0x4000 },
        .{ .offset = 0x100, .start = 0xff00, .len = 0x80 },
        .{ .in = .{ .id = .save_ram, .at = 0 }, .start = 0xa000, .select = 0xffffffffffffe000, .len = 0x8000 },
        .{ .flags = 4, .in = .{ .id = .system_ram, .at = 0x2000 }, .start = 0x10000, .select = 0xffffa000, .len = 0x6000 },
    },
};

pub const sameboy_gb: Core = .{
    .save_ram = 0x8000,
    .system_ram = 0x2000,
    .video_ram = 0x2000,
    .descriptors = &.{
        .{ .start = 0xffff, .len = 1 },
        .{ .start = 0xff80, .len = 0x80 },
        .{ .in = .{ .id = .system_ram, .at = 0 }, .start = 0xc000, .len = 0x1000 },
        .{ .in = .{ .id = .system_ram, .at = 0x1000 }, .start = 0xd000, .len = 0x1000 },
        .{ .in = .{ .id = .save_ram, .at = 0 }, .start = 0xa000, .len = 0x2000 },
        .{ .in = .{ .id = .video_ram, .at = 0 }, .start = 0x8000, .len = 0x2000 },
        .{ .flags = 1, .start = 0, .len = 0x4000 },
        .{ .flags = 1, .start = 0x4000, .len = 0x4000 },
        .{ .start = 0xfe00, .select = 0xffffff00, .len = 0xa0 },
        .{ .in = .{ .id = .video_ram, .at = 0 }, .start = 0x10000, .select = 0xffff0000, .len = 0 },
        .{ .start = 0xff00, .select = 0xffffff00, .len = 0x80 },
    },
};

pub const sameboy_gb_no_sram: Core = .{
    .system_ram = 0x2000,
    .video_ram = 0x2000,
    .descriptors = &.{
        .{ .start = 0xffff, .len = 1 },
        .{ .start = 0xff80, .len = 0x80 },
        .{ .in = .{ .id = .system_ram, .at = 0 }, .start = 0xc000, .len = 0x1000 },
        .{ .in = .{ .id = .system_ram, .at = 0x1000 }, .start = 0xd000, .len = 0x1000 },
        .{ .null_ptr = true, .start = 0xa000, .len = 0x2000 },
        .{ .in = .{ .id = .video_ram, .at = 0 }, .start = 0x8000, .len = 0x2000 },
        .{ .flags = 1, .start = 0, .len = 0x4000 },
        .{ .flags = 1, .start = 0x4000, .len = 0x4000 },
        .{ .start = 0xfe00, .select = 0xffffff00, .len = 0xa0 },
        .{ .in = .{ .id = .video_ram, .at = 0 }, .start = 0x10000, .select = 0xffff0000, .len = 0 },
        .{ .start = 0xff00, .select = 0xffffff00, .len = 0x80 },
    },
};

pub const sameboy_gbc: Core = .{
    .save_ram = 0x8000,
    .system_ram = 0x8000,
    .video_ram = 0x4000,
    .descriptors = &.{
        .{ .start = 0xffff, .len = 1 },
        .{ .start = 0xff80, .len = 0x80 },
        .{ .in = .{ .id = .system_ram, .at = 0 }, .start = 0xc000, .len = 0x1000 },
        .{ .in = .{ .id = .system_ram, .at = 0x1000 }, .start = 0xd000, .len = 0x1000 },
        .{ .in = .{ .id = .save_ram, .at = 0 }, .start = 0xa000, .len = 0x2000 },
        .{ .in = .{ .id = .video_ram, .at = 0 }, .start = 0x8000, .len = 0x2000 },
        .{ .flags = 1, .start = 0, .len = 0x4000 },
        .{ .flags = 1, .start = 0x4000, .len = 0x4000 },
        .{ .start = 0xfe00, .select = 0xffffff00, .len = 0xa0 },
        .{ .in = .{ .id = .system_ram, .at = 0x2000 }, .start = 0x10000, .select = 0xffff0000, .len = 0x6000 },
        .{ .start = 0xff00, .select = 0xffffff00, .len = 0x80 },
    },
};

pub const fceumm: Core = .{
    .save_ram = 0x2000,
    .system_ram = 0x800,
    .descriptors = &.{
        .{ .in = .{ .id = .system_ram, .at = 0 }, .start = 0, .len = 0x400 },
        .{ .in = .{ .id = .system_ram, .at = 0x400 }, .start = 0x400, .len = 0x400 },
        .{ .in = .{ .id = .save_ram, .at = 0 }, .start = 0x6000, .len = 0x400 },
        .{ .in = .{ .id = .save_ram, .at = 0x400 }, .start = 0x6400, .len = 0x400 },
        .{ .in = .{ .id = .save_ram, .at = 0x800 }, .start = 0x6800, .len = 0x400 },
        .{ .in = .{ .id = .save_ram, .at = 0xc00 }, .start = 0x6c00, .len = 0x400 },
        .{ .in = .{ .id = .save_ram, .at = 0x1000 }, .start = 0x7000, .len = 0x400 },
        .{ .in = .{ .id = .save_ram, .at = 0x1400 }, .start = 0x7400, .len = 0x400 },
        .{ .in = .{ .id = .save_ram, .at = 0x1800 }, .start = 0x7800, .len = 0x400 },
        .{ .in = .{ .id = .save_ram, .at = 0x1c00 }, .start = 0x7c00, .len = 0x400 },
        .{ .start = 0x2000, .len = 4, .name = "PPUREG" },
        .{ .start = 0x80002000, .select = 0x80000000, .disconnect = 0x80000000, .len = 0x800, .name = "NTARAM" },
        .{ .start = 0x80003000, .select = 0x80000000, .disconnect = 0x80000000, .len = 0x20, .name = "PALRAM" },
        .{ .start = 0x80004000, .select = 0x80000000, .disconnect = 0x80000000, .len = 0x100, .name = "OAM" },
    },
};

pub const nestopia: Core = .{
    .save_ram = 0x2000,
    .system_ram = 0x800,
    .descriptors = &.{
        .{ .flags = 4, .in = .{ .id = .system_ram, .at = 0 }, .start = 0, .len = 0x800 },
        .{ .flags = 4, .in = .{ .id = .system_ram, .at = 0 }, .start = 0x800, .len = 0x800 },
        .{ .flags = 4, .in = .{ .id = .system_ram, .at = 0 }, .start = 0x1000, .len = 0x800 },
        .{ .flags = 4, .in = .{ .id = .system_ram, .at = 0 }, .start = 0x1800, .len = 0x800 },
        .{ .flags = 8, .in = .{ .id = .save_ram, .at = 0 }, .start = 0x6000, .len = 0x2000 },
        .{ .flags = 1, .start = 0x8000, .len = 0x2000 },
        .{ .flags = 1, .start = 0xa000, .len = 0x2000 },
        .{ .flags = 1, .start = 0xc000, .len = 0x2000 },
        .{ .flags = 1, .start = 0xe000, .len = 0x2000 },
        .{ .flags = 1, .start = 0x80000000, .select = 0x8000fc00, .len = 0x400, .name = "PPUCHR" },
        .{ .flags = 1, .start = 0x80000400, .select = 0x8000fc00, .len = 0x400, .name = "PPUCHR" },
        .{ .flags = 1, .start = 0x80000800, .select = 0x8000fc00, .len = 0x400, .name = "PPUCHR" },
        .{ .flags = 1, .start = 0x80000c00, .select = 0x8000fc00, .len = 0x400, .name = "PPUCHR" },
        .{ .flags = 1, .start = 0x80001000, .select = 0x8000fc00, .len = 0x400, .name = "PPUCHR" },
        .{ .flags = 1, .start = 0x80001400, .select = 0x8000fc00, .len = 0x400, .name = "PPUCHR" },
        .{ .flags = 1, .start = 0x80001800, .select = 0x8000fc00, .len = 0x400, .name = "PPUCHR" },
        .{ .flags = 1, .start = 0x80001c00, .select = 0x8000fc00, .len = 0x400, .name = "PPUCHR" },
        .{ .start = 0x80002000, .select = 0x8000f000, .len = 0x1000, .name = "PPUNTA" },
        .{ .start = 0x80003f00, .select = 0x8000ffe0, .len = 0x20, .name = "PPUPAL" },
        .{ .start = 0x80004000, .select = 0x8000ff00, .len = 0x100, .name = "PPUOAM" },
    },
};

pub const nestopia_no_sram: Core = .{
    .system_ram = 0x800,
    .descriptors = &.{
        .{ .flags = 4, .in = .{ .id = .system_ram, .at = 0 }, .start = 0, .len = 0x800 },
        .{ .flags = 4, .in = .{ .id = .system_ram, .at = 0 }, .start = 0x800, .len = 0x800 },
        .{ .flags = 4, .in = .{ .id = .system_ram, .at = 0 }, .start = 0x1000, .len = 0x800 },
        .{ .flags = 4, .in = .{ .id = .system_ram, .at = 0 }, .start = 0x1800, .len = 0x800 },
        .{ .flags = 1, .start = 0x8000, .len = 0x2000 },
        .{ .flags = 1, .start = 0xa000, .len = 0x2000 },
        .{ .flags = 1, .start = 0xc000, .len = 0x2000 },
        .{ .flags = 1, .start = 0xe000, .len = 0x2000 },
        .{ .flags = 1, .start = 0x80000000, .select = 0x8000fc00, .len = 0x400, .name = "PPUCHR" },
        .{ .flags = 1, .start = 0x80000400, .select = 0x8000fc00, .len = 0x400, .name = "PPUCHR" },
        .{ .flags = 1, .start = 0x80000800, .select = 0x8000fc00, .len = 0x400, .name = "PPUCHR" },
        .{ .flags = 1, .start = 0x80000c00, .select = 0x8000fc00, .len = 0x400, .name = "PPUCHR" },
        .{ .flags = 1, .start = 0x80001000, .select = 0x8000fc00, .len = 0x400, .name = "PPUCHR" },
        .{ .flags = 1, .start = 0x80001400, .select = 0x8000fc00, .len = 0x400, .name = "PPUCHR" },
        .{ .flags = 1, .start = 0x80001800, .select = 0x8000fc00, .len = 0x400, .name = "PPUCHR" },
        .{ .flags = 1, .start = 0x80001c00, .select = 0x8000fc00, .len = 0x400, .name = "PPUCHR" },
        .{ .start = 0x80002000, .select = 0x8000f000, .len = 0x1000, .name = "PPUNTA" },
        .{ .start = 0x80003f00, .select = 0x8000ffe0, .len = 0x20, .name = "PPUPAL" },
        .{ .start = 0x80004000, .select = 0x8000ff00, .len = 0x100, .name = "PPUOAM" },
    },
};
