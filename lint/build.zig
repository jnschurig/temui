const std = @import("std");
const zlinter = @import("zlinter");
const LazyPath = std.Build.LazyPath;

pub fn build(b: *std.Build) void {
    const lint = b.step("lint", "Run every linter on the files git tracks");

    const check_comments_module = b.createModule(.{
        .root_source_file = b.path("src/check_comments.zig"),
        .target = b.graph.host,
    });
    const run_tests = b.addRunArtifact(b.addTest(.{ .root_module = check_comments_module }));
    b.step("test", "Test the lint package itself").dependOn(&run_tests.step);
    lint.dependOn(&run_tests.step);

    const check_comments = b.addRunArtifact(b.addExecutable(.{ .name = "check-comments", .root_module = check_comments_module }));
    check_comments.setCwd(b.path(".."));
    check_comments.has_side_effects = true;
    b.step("comments", "Run only the comment check").dependOn(&check_comments.step);
    lint.dependOn(&check_comments.step);

    const run_tool = b.addExecutable(.{ .name = "run-tool", .root_module = b.createModule(.{
        .root_source_file = b.path("src/run_tool.zig"),
        .target = b.graph.host,
    }) });
    const shellcheck = addTool(b, run_tool, "shell", &.{ "shellcheck", "--format=gcc", "{files}" });
    const shfmt = addTool(b, run_tool, "shell", &.{ "shfmt", "-i", "2", "-d", "{files}" });
    const actionlint = addTool(b, run_tool, "workflows", &.{ "actionlint", "-oneline", "{files}" });
    const clang_tidy = addTool(b, run_tool, "c", &.{
        "clang-tidy",
        "--quiet",
        "--warnings-as-errors=*",
        "--checks=" ++ clang_tidy_checks,
        "{files}",
        "--",
        "-std=c99",
        "-Wall",
        "-Wextra",
        "-target",
        "x86_64-linux-musl",
        "-nostdinc",
    });
    for ([_]LazyPath{
        LazyPath.zig_lib.path(b, "include"),
        LazyPath.zig_lib.path(b, "libc/include/x86_64-linux-musl"),
        LazyPath.zig_lib.path(b, "libc/include/generic-musl"),
        b.path("../vendor/lua"),
        b.path("../vendor/miniaudio"),
        b.path("../vendor/stb_sprintf"),
    }) |headers| {
        clang_tidy.addArg("-isystem");
        clang_tidy.addDirectoryArg(headers);
    }
    for ([_]*std.Build.Step.Run{ shellcheck, shfmt, actionlint, clang_tidy }) |tool| lint.dependOn(&tool.step);

    lint.dependOn(zlinterStep(b));
}

const clang_tidy_checks = "-*,clang-diagnostic-*,clang-analyzer-*,bugprone-*,cert-*,misc-*,performance-*,portability-*" ++
    ",-bugprone-easily-swappable-parameters,-bugprone-signed-bitwise,-hicpp-signed-bitwise" ++
    ",-misc-include-cleaner,-misc-no-recursion,-misc-use-internal-linkage";

fn addTool(b: *std.Build, run_tool: *std.Build.Step.Compile, group: []const u8, command: []const []const u8) *std.Build.Step.Run {
    const run = b.addRunArtifact(run_tool);
    run.setName(command[0]);
    run.addArg(group);
    run.addArgs(command);
    run.setCwd(b.path(".."));
    run.has_side_effects = true;
    return run;
}

fn zlinterStep(b: *std.Build) *std.Build.Step {
    var builder = zlinter.builder(b, .{});
    builder.addRule(.{ .builtin = .no_unused }, .{ .container_declaration = .@"error" });
    builder.addRule(.{ .builtin = .no_deprecated }, .{ .severity = .@"error" });
    builder.addRule(.{ .builtin = .no_redundant_comptime }, .{ .severity = .@"error" });
    builder.addRule(.{ .builtin = .no_orelse_unreachable }, .{ .severity = .@"error" });
    builder.addRule(.{ .builtin = .file_naming }, .{});
    builder.addRule(.{ .builtin = .function_naming }, .{ .exclude_export = true, .function_arg_that_is_type = .off });
    builder.addPaths(.{
        .include_dirs = &.{ b.path("../src"), b.path("../bench"), b.path("../testcore"), b.path("../scripts"), b.path("src") },
        .include_files = &.{ b.path("../build.zig"), b.path("build.zig") },
    });
    return builder.build();
}
