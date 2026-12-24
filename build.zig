//! temui's build. Steps:
//!
//!   run                 build and run temui (pass its arguments after --)
//!   test                the unit tests, in parallel shards, after check-tests
//!   test-bin            the test binary as zig-out/bin/temui-tests, for
//!                       scripts/stress-tests.sh
//!   check-tests         every file with tests is imported by its test root
//!   cross               the six release targets, zig-out/<os>-<arch>/;
//!                       cross-linux, cross-windows and cross-macos build two
//!   bench               zig-out/bin/temui-bench (renderer, wake and control
//!                       server benchmarks)
//!   bench-wake          run temui-bench wake (pass options after --)
//!   bench-control       run temui-bench control (pass options after --)
//!   bench-test          temui-bench's unit tests, after check-tests
//!   lint                every linter, from the package in lint/
//!
//! Options beside the standard -Dtarget and -Doptimize:
//!
//!   -Dupdate-goldens    rewrite renderer golden files that differ
//!   -Dtest-filter=...   run only the tests whose names contain this
//!   -Dtest-shards=N     processes the unit tests are spread over (default half
//!                       the CPUs, at most 8; 1: one test at a time)
//!   -Dbench-optimize=.. temui-bench's optimize mode (default fast)

const std = @import("std");
const zon = @import("build.zig.zon");

/// The six release targets (D2). Directory names are `<os>-<arch>`.
const cross_targets = [_]struct { name: []const u8, triple: []const u8 }{
    .{ .name = "linux-x86_64", .triple = "x86_64-linux-gnu.2.28" },
    .{ .name = "linux-aarch64", .triple = "aarch64-linux-gnu.2.28" },
    .{ .name = "macos-x86_64", .triple = "x86_64-macos" },
    .{ .name = "macos-aarch64", .triple = "aarch64-macos" },
    .{ .name = "windows-x86_64", .triple = "x86_64-windows.win10_rs4" },
    .{ .name = "windows-aarch64", .triple = "aarch64-windows.win10_rs4" },
};

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Native build: zig-out/bin/temui
    const exe = makeExe(b, target, optimize);
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Run temui").dependOn(&run_cmd.step);

    // Test core (D14): zig-out/lib/temui_test_libretro.{so,dylib}, or
    // zig-out/bin/temui_test_libretro.dll on Windows.
    const testcore = makeTestCore(b, target, optimize);
    b.getInstallStep().dependOn(&b.addInstallArtifact(testcore, .{
        .dest_sub_path = testCoreFileName(b, target),
        .implib_dir = .disabled,
    }).step);

    // Tests get their own module so the paths below never reach the release
    // binary. They're imported as `test_options`, only from test blocks.
    const test_options = b.addOptions();
    test_options.addOptionPath("test_core_path", testcore.getEmittedBin());
    test_options.addOptionPath("testcore_rom", b.path("testdata/testcore.rom"));
    // A real libretro .sig (no library), a parse-and-verify vector for key 1.
    test_options.addOptionPath("sig_vector", b.path("testdata/sig/snes9x_libretro.so.sig"));
    // The protocol's documentation: its examples are parsed.
    test_options.addOptionPath("protocol_doc", b.path("docs/protocol.md"));
    // The built binary, for the end-to-end `play` smoke test (a subprocess).
    test_options.addOptionPath("temui_exe", exe.getEmittedBin());
    // One option per file, so editing a golden invalidates the cached test run.
    for ([_][]const u8{ "xrgb8888", "rgb565", "0rgb1555" }) |f| {
        test_options.addOptionPath(b.fmt("golden_{s}", .{f}), b.path(b.fmt("testdata/golden/testcore-{s}-f60.ppm", .{f})));
    }
    // Renderer goldens (testdata/golden/render-*): read and, with
    // -Dupdate-goldens, rewritten by the tests themselves.
    const update_goldens = b.option(bool, "update-goldens", "Rewrite renderer golden files that differ (the test still fails)") orelse false;
    test_options.addOption(bool, "update_goldens", update_goldens);
    test_options.addOption([]const u8, "golden_dir", try b.root.joinString(b.allocator, "testdata/golden"));
    const test_mod = makeModule(b, target, optimize, "src/main.zig");
    test_mod.addImport("test_options", test_options.createModule());
    // The test core's sizes, option keys and SRAM layout (testcore/spec.zig).
    test_mod.addImport("testcore_spec", b.createModule(.{ .root_source_file = b.path("testcore/spec.zig") }));
    const test_filters = b.option([]const []const u8, "test-filter", "Run only the tests whose names contain this (repeatable)") orelse &.{};
    // The stock runner, able to run a part of the tests (`--shard`).
    test_mod.addImport("stock_runner", b.createModule(.{ .root_source_file = std.Build.LazyPath.zig_lib.path(b, "compiler/test_runner.zig") }));
    const tests = b.addTest(.{
        .root_module = test_mod,
        .filters = test_filters,
        .test_runner = .{ .path = b.path("scripts/test_runner.zig"), .mode = .server },
    });
    // A file with tests that its test root doesn't import would silently
    // never run them: `test` and `bench-test` fail naming it.
    const check_tests = addCheckTests(b);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(check_tests);
    // One binary, run once per shard; `zig build` runs the steps in parallel.
    const default_shards = @min(8, @max(1, (std.Thread.getCpuCount() catch 2) / 2));
    const shards = b.option(usize, "test-shards", "Processes the unit tests are spread over (default: half the CPUs, at most 8)") orelse default_shards;
    if (shards == 0) return error.TestShardsIsZero;
    for (1..shards + 1) |i| {
        const run = b.addRunArtifact(tests);
        run.setName(b.fmt("run test shard {d}/{d}", .{ i, shards }));
        run.addArg(b.fmt("--shard={d}/{d}", .{ i, shards }));
        try addRenderGoldenInputs(b, run);
        if (update_goldens) run.has_side_effects = true;
        test_step.dependOn(&run.step);
    }
    // The same binary, installed as zig-out/bin/temui-tests, for
    // scripts/stress-tests.sh (which runs it repeatedly; `test` is cached).
    b.step("test-bin", "Build the unit-test binary (for scripts/stress-tests.sh)").dependOn(
        &b.addInstallArtifact(tests, .{ .dest_sub_path = b.fmt("temui-tests{s}", .{target.result.exeFileExt()}) }).step,
    );

    // Cross build: zig-out/<os>-<arch>/temui[.exe]. macOS targets need the
    // macOS SDK (miniaudio's Core Audio backend), so they build only on a
    // macOS host; CI builds them on a macOS runner (`cross-macos`).
    const cross_step = b.step("cross", "Build all six release targets");
    const cross_os_steps = [_]*std.Build.Step{
        b.step("cross-linux", "Build both Linux release targets"),
        b.step("cross-windows", "Build both Windows release targets"),
        b.step("cross-macos", "Build both macOS release targets (needs a macOS host)"),
    };
    for (cross_os_steps) |s| cross_step.dependOn(s);
    for (cross_targets) |ct| {
        const query = try std.Target.Query.parse(.{ .arch_os_abi = ct.triple });
        const cross_target = b.resolveTargetQuery(query);
        const os_step = cross_os_steps[
            switch (cross_target.result.os.tag) {
                .linux => 0,
                .windows => 1,
                .macos => 2,
                else => unreachable,
            }
        ];
        const cross_exe = makeExe(b, cross_target, optimize);
        const install = b.addInstallArtifact(cross_exe, .{
            .dest_dir = .{ .override = .{ .custom = ct.name } },
        });
        os_step.dependOn(&install.step);
        const install_core = b.addInstallArtifact(makeTestCore(b, cross_target, optimize), .{
            .dest_dir = .{ .override = .{ .custom = ct.name } },
            .dest_sub_path = testCoreFileName(b, cross_target),
            .implib_dir = .disabled,
            .pdb_dir = .disabled,
        });
        os_step.dependOn(&install_core.step);
    }

    addBench(b, target, check_tests);
    addLint(b);
}

fn addLint(b: *std.Build) void {
    const run = std.Build.Step.Run.create(b, "lint package");
    run.addFileArg(.zig_exe);
    run.addArgs(&.{ "build", "lint" });
    run.setCwd(b.path("lint"));
    run.has_side_effects = true;
    b.step("lint", "Run every linter (lint/, a package of its own)").dependOn(&run.step);
}

/// `check-tests` (scripts/check_tests.zig): fails naming every file under
/// `src/` or `bench/` that has a top-level `test` but isn't imported by
/// `src/main.zig` or `bench/main.zig`.
fn addCheckTests(b: *std.Build) *std.Build.Step {
    const exe = b.addExecutable(.{ .name = "check_tests", .root_module = b.createModule(.{
        .root_source_file = b.path("scripts/check_tests.zig"),
        .target = b.graph.host,
    }) });
    const run = b.addRunArtifact(exe);
    run.setCwd(b.path("."));
    run.addArgs(&.{ "src/main.zig", "bench/main.zig" });
    // It reads the source tree, which the cache doesn't track: run it every time.
    run.has_side_effects = true;
    const step = b.step("check-tests", "Check that every file with tests is imported by its test root");
    step.dependOn(&run.step);
    return step;
}

/// `temui-bench` (bench/): renderer encode, live-terminal, wake and control
/// server benchmarks.
/// Never built by the default, `test` or `cross` steps. CI runs `bench-test`
/// on Linux and macOS, so a change to temui that breaks the bench fails there.
fn addBench(b: *std.Build, target: std.Build.ResolvedTarget, check_tests: *std.Build.Step) void {
    // Measurements need optimized code, so the bench has its own optimize
    // option; `-Doptimize` (temui's) does not apply to it.
    const optimize = b.option(std.lang.Optimize, "bench-optimize", "Optimize mode for temui-bench (default fast)") orelse .fast;
    const exe = b.addExecutable(.{ .name = "temui-bench", .root_module = benchModule(b, target, optimize) });
    b.step("bench", "Build temui-bench (renderer, wake and control server benchmarks)").dependOn(&b.addInstallArtifact(exe, .{}).step);
    // Speed checks that tests don't make (D14): reported, never failed on.
    const wake = b.addRunArtifact(exe);
    wake.addArg("wake");
    wake.addPassthruArgs();
    b.step("bench-wake", "Run temui-bench wake (deadline wake accuracy; pass options after --)").dependOn(&wake.step);

    const control = b.addRunArtifact(exe);
    control.addArg("control");
    control.addPassthruArgs();
    b.step("bench-control", "Run temui-bench control (the control server's cost; pass options after --)").dependOn(&control.step);

    // Its own tests (scenes, stats) keep safety checks on.
    const tests = b.addTest(.{ .root_module = benchModule(b, target, .debug) });
    const test_step = b.step("bench-test", "Run temui-bench unit tests");
    test_step.dependOn(check_tests);
    test_step.dependOn(&b.addRunArtifact(tests).step);
}

/// The bench, with the temui and the test core it runs built as it is.
fn benchModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
) *std.Build.Module {
    const options = b.addOptions();
    options.addOption([]const u8, "optimize", @tagName(optimize));
    options.addOptionPath("temui_exe", makeExe(b, target, optimize).getEmittedBin());
    options.addOptionPath("test_core_path", makeTestCore(b, target, optimize).getEmittedBin());
    options.addOptionPath("testcore_rom", b.path("testdata/testcore.rom"));
    return b.createModule(.{
        .root_source_file = b.path("bench/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = target.result.os.tag != .windows,
        .imports = &.{
            .{ .name = "bench_options", .module = options.createModule() },
            .{ .name = "temui", .module = makeModule(b, target, optimize, "src/lib.zig") },
        },
    });
}

fn makeExe(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
) *std.Build.Step.Compile {
    return b.addExecutable(.{ .name = "temui", .root_module = makeModule(b, target, optimize, "src/main.zig") });
}

/// Zig 0.17 has no @cImport; C headers are translated by the build system.
fn libretroModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
) *std.Build.Module {
    return b.addTranslateC(.{
        .root_source_file = b.path("vendor/libretro/libretro.h"),
        .target = target,
        .optimize = optimize,
    }).createModule();
}

/// The in-repo test core (testcore/main.zig), a libretro shared library.
fn makeTestCore(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
) *std.Build.Step.Compile {
    return b.addLibrary(.{
        .name = "temui_test_libretro",
        .linkage = .dynamic,
        .root_module = b.createModule(.{
            .root_source_file = b.path("testcore/main.zig"),
            .target = target,
            .optimize = optimize,
            // C stdio, for the opt-in stdout marker (temui_test_stdout_marker).
            .link_libc = true,
            .imports = &.{.{ .name = "libretro", .module = libretroModule(b, target, optimize) }},
        }),
    });
}

/// libretro cores are named `<name>_libretro.<ext>`, without a `lib` prefix.
fn testCoreFileName(b: *std.Build, target: std.Build.ResolvedTarget) []const u8 {
    return b.fmt("temui_test_libretro{s}", .{target.result.dynamicLibSuffix()});
}

/// A module rooted at `root` (`src/main.zig` for temui, `src/lib.zig` for
/// tools) with the libretro header and stb_sprintf set up.
fn makeModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    root: []const u8,
) *std.Build.Module {
    const options = b.addOptions();
    options.addOption([]const u8, "version", zon.version);

    const mod = b.createModule(.{
        .root_source_file = b.path(root),
        .target = target,
        .optimize = optimize,
        // glibc/libSystem are needed to dlopen cores later (D2, D3).
        .link_libc = target.result.os.tag != .windows,
        .imports = &.{
            .{ .name = "build_options", .module = options.createModule() },
            .{ .name = "libretro", .module = libretroModule(b, target, optimize) },
        },
    });

    // Core log formatting (src/libretro/core_log.c): see vendor/stb_sprintf.
    mod.addIncludePath(b.path("vendor/stb_sprintf"));
    mod.addCSourceFile(.{ .file = b.path("src/libretro/core_log.c"), .flags = &.{"-std=c99"} });
    mod.linkLibrary(miniaudio(b, target, optimize));
    mod.linkLibrary(lua(b, target, optimize));
    return mod;
}

/// Lua's library sources (vendor/lua): everything but the stand-alone
/// interpreter and compiler (`lua.c`, `luac.c`, not vendored).
const lua_sources = [_][]const u8{
    "lapi.c",    "lauxlib.c",  "lbaselib.c", "lcode.c",    "lcorolib.c", "lctype.c",
    "ldblib.c",  "ldebug.c",   "ldo.c",      "ldump.c",    "lfunc.c",    "lgc.c",
    "linit.c",   "liolib.c",   "llex.c",     "lmathlib.c", "lmem.c",     "loadlib.c",
    "lobject.c", "lopcodes.c", "loslib.c",   "lparser.c",  "lstate.c",   "lstring.c",
    "lstrlib.c", "ltable.c",   "ltablib.c",  "ltm.c",      "lundump.c",  "lutf8lib.c",
    "lvm.c",     "lzio.c",
};

/// Static libraries already made, by name, target triple, CPU model and
/// optimize mode. The CPU model keeps a native (`-mcpu=native`) library out
/// of a cross build with the same triple.
var static_libs: std.StringHashMapUnmanaged(*std.Build.Step.Compile) = .empty;

/// The library `make` builds, made once per target and optimize mode
/// however many modules link it.
fn cachedLib(
    b: *std.Build,
    name: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    make: *const fn (*std.Build, std.Build.ResolvedTarget, std.lang.Optimize) *std.Build.Step.Compile,
) *std.Build.Step.Compile {
    const triple = target.result.zigTriple(b.allocator) catch @panic("OOM");
    const cpu = target.result.cpu;
    const features: []const u8 = std.mem.asBytes(&cpu.features.ints);
    const key = b.fmt("{s}/{s}/{s}/{x}/{s}", .{ name, triple, cpu.model.name, features, @tagName(optimize) });
    if (static_libs.get(key)) |lib| return lib;
    const lib = make(b, target, optimize);
    static_libs.put(b.allocator, key, lib) catch @panic("OOM");
    return lib;
}

/// Lua and its shim (src/config/lua_shim.c, see vendor/lua) as a static
/// library, made once per target and optimize mode.
fn lua(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
) *std.Build.Step.Compile {
    return cachedLib(b, "lua", target, optimize, makeLua);
}

fn makeLua(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
) *std.Build.Step.Compile {
    const mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    // POSIX extras (mkstemp, popen) on Linux and macOS; Windows gets its own
    // from luaconf.h. Never LUA_USE_DLOPEN: config loads no C modules.
    const flags: []const []const u8 = switch (target.result.os.tag) {
        .linux, .macos => &.{ "-std=c99", "-DLUA_USE_POSIX" },
        else => &.{"-std=c99"},
    };
    mod.addIncludePath(b.path("vendor/lua"));
    mod.addCSourceFiles(.{ .root = b.path("vendor/lua"), .files = &lua_sources, .flags = flags });
    mod.addCSourceFile(.{ .file = b.path("src/config/lua_shim.c"), .flags = flags });
    return b.addLibrary(.{ .name = "lua", .linkage = .static, .root_module = mod });
}

/// miniaudio and its shim (src/audio/ma_shim.c, see vendor/miniaudio) as a
/// static library, made once per target and optimize mode: the ~97k-line
/// implementation is compiled once however many modules link it.
fn miniaudio(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
) *std.Build.Step.Compile {
    return cachedLib(b, "miniaudio", target, optimize, makeMiniaudio);
}

fn makeMiniaudio(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
) *std.Build.Step.Compile {
    const mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        // miniaudio needs the C runtime everywhere, Windows included (Zig's
        // bundled mingw-w64 against the UCRT, which ships with Windows 10).
        .link_libc = true,
    });
    mod.addIncludePath(b.path("vendor/miniaudio"));
    mod.addCSourceFile(.{ .file = b.path("src/audio/ma_shim.c"), .flags = &.{"-std=c99"} });
    const lib = b.addLibrary(.{ .name = "miniaudio", .linkage = .static, .root_module = mod });
    if (target.result.os.tag == .macos) addMacSdk(b, lib, target);
    return lib;
}

/// Core Audio's headers come from the macOS SDK, which Zig doesn't ship.
/// A native build finds it by itself, but an explicit `-Dtarget=*-macos` does
/// not, so the SDK's include and framework dirs are added as system paths.
/// The frameworks are loaded at run time, so nothing is linked from them.
/// On another host (or with no SDK installed) the build fails with a message
/// rather than a missing-header error.
fn addMacSdk(b: *std.Build, lib: *std.Build.Step.Compile, target: std.Build.ResolvedTarget) void {
    const sdk = if (b.graph.host.result.os.tag == .macos)
        std.zig.system.darwin.getSdk(b.allocator, b.graph.io, &target.result)
    else
        null;
    const root = sdk orelse {
        const msg = if (b.graph.host.result.os.tag == .macos)
            "macOS targets need the macOS SDK (for Core Audio's headers): run `xcode-select --install`"
        else
            "macOS targets need a macOS host (the macOS SDK, for Core Audio's headers)";
        lib.step.dependOn(&b.addFail(msg).step);
        return;
    };
    lib.root_module.addSystemIncludePath(.{ .cwd_relative = b.pathJoin(&.{ root, "usr/include" }) });
    lib.root_module.addSystemFrameworkPath(.{ .cwd_relative = b.pathJoin(&.{ root, "System/Library/Frameworks" }) });
}

/// Makes the test run depend on every `testdata/golden/render-*` file, so
/// editing or regenerating one invalidates the cached result.
fn addRenderGoldenInputs(b: *std.Build, run: *std.Build.Step.Run) !void {
    const io = b.graph.io;
    var dir = try b.root.openDir(io, "testdata/golden", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        if (e.kind != .file or !std.mem.startsWith(u8, e.name, "render-")) continue;
        run.addFileInput(b.path(b.fmt("testdata/golden/{s}", .{e.name})));
    }
}
