const std = @import("std");

pub fn build(b: *std.Build) void {
    const root = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = b.graph.host,
    });

    const run_tests = b.addRunArtifact(b.addTest(.{ .root_module = root }));
    b.step("test", "Test the comment check itself").dependOn(&run_tests.step);

    const check_comments = b.addRunArtifact(b.addExecutable(.{ .name = "check-comments", .root_module = root }));
    check_comments.setCwd(b.path(".."));
    check_comments.has_side_effects = true;

    const lint = b.step("lint", "Run every linter on the files git tracks");
    lint.dependOn(&run_tests.step);
    lint.dependOn(&check_comments.step);
}
