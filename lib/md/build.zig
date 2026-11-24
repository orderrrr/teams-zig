const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{ .whitelist = null, .default_target = .{} });
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = null });

    const md = b.addModule("md", .{
        .root_source_file = b.path("src/root.zig"),
        .imports = &.{},
        .target = target,
        .optimize = optimize,
        .link_libc = null,
        .link_libcpp = null,
        .single_threaded = null,
        .strip = null,
        .unwind_tables = null,
        .dwarf_format = null,
        .code_model = .default,
        .stack_protector = null,
        .stack_check = null,
        .sanitize_c = null,
        .sanitize_thread = null,
        .fuzz = null,
        .valgrind = null,
        .pic = null,
        .red_zone = null,
        .omit_frame_pointer = null,
        .error_tracing = null,
        .no_builtin = null,
        .patchable_function_entry = 0,
    });

    const tests = b.addTest(.{
        .name = "test",
        .root_module = md,
        .max_rss = 0,
        .filters = &.{},
        .test_runner = null,
        .use_llvm = null,
        .use_lld = null,
        .zig_lib_dir = null,
        .emit_object = false,
    });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run the md tests");
    test_step.dependOn(&run_tests.step);
}
