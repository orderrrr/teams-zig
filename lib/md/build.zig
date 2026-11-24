const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{ .whitelist = null, .default_target = .{} });
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = null });

    const md = b.addModule("md", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const run_tests = b.addRunArtifact(b.addTest(.{ .root_module = md }));
    const test_step = b.step("test", "Run the md tests");
    test_step.dependOn(&run_tests.step);
}
