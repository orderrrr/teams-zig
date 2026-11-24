const std = @import("std");

/// The release binary's target: Apple silicon Macs (the owner's answer, docs/PLAN.md M8).
const release_target_query: std.Target.Query = .{ .cpu_arch = .aarch64, .os_tag = .macos };

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{ .whitelist = null, .default_target = .{} });
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = null });

    const md = addMd(b, target, optimize);
    const teams = b.addModule("teams", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    teams.addImport("md", md);
    linkMacos(b, teams, target);
    const exe = addExe(b, .{ .teams = teams, .md = md }, target, optimize);
    b.installArtifact(exe);

    const run_command = b.addRunArtifact(exe);
    run_command.step.dependOn(b.getInstallStep());
    run_command.addPassthruArgs();
    const run_step = b.step("run", "Run teams-zig");
    run_step.dependOn(&run_command.step);

    const run_md_tests = b.addRunArtifact(b.addTest(.{ .root_module = md }));
    const run_teams_tests = b.addRunArtifact(b.addTest(.{ .root_module = teams }));
    const run_exe_tests = b.addRunArtifact(b.addTest(.{ .root_module = exe.root_module }));
    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_md_tests.step);
    test_step.dependOn(&run_teams_tests.step);
    test_step.dependOn(&run_exe_tests.step);

    const release_target = b.resolveTargetQuery(release_target_query);
    const release_md = addMd(b, release_target, .ReleaseSafe);
    const release_teams = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .imports = &.{.{ .name = "md", .module = release_md }},
        .target = release_target,
        .optimize = .ReleaseSafe,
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
    linkMacos(b, release_teams, release_target);
    const release_imports: ExeImports = .{ .teams = release_teams, .md = release_md };
    const release_exe = addExe(b, release_imports, release_target, .ReleaseSafe);
    // Named teams-zig, as users run it; the release's tar file name carries the target.
    const install_release = b.addInstallArtifact(release_exe, .{
        .dest_dir = .{ .override = .{ .custom = "release" } },
        .pdb_dir = .default,
        .compiler_rt_dyn_lib_dir = .default,
        .h_dir = .default,
        .implib_dir = .default,
        .dylib_symlinks = null,
        .dest_sub_path = "teams-zig",
    });
    const release_step = b.step("release", "Build zig-out/release/teams-zig for aarch64-macos");
    release_step.dependOn(&install_release.step);
}

/// The Markdown library in `lib/md`, imported by path: it is part of this repo, not a package
/// dependency.
fn addMd(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path("lib/md/src/root.zig"),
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
}

/// The modules the executable imports, by name, so they can't swap.
const ExeImports = struct {
    teams: *std.Build.Module,
    md: *std.Build.Module,
};

fn addExe(
    b: *std.Build,
    imports: ExeImports,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Step.Compile {
    const exe = b.addExecutable(.{
        .name = "teams-zig",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "teams", .module = imports.teams },
                .{ .name = "md", .module = imports.md },
            },
        }),
    });
    // The MCP server's `serverInfo` names this version.
    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", @import("build.zig.zon").version);
    exe.root_module.addOptions("build_options", build_options);
    return exe;
}

/// Links the Apple frameworks teams-zig uses. For a named target, even the host's own, Zig
/// doesn't look for the macOS SDK, so its framework and library folders are added from
/// `xcrun` (docs/PLAN.md M8, facts checked on this Mac).
fn linkMacos(b: *std.Build, module: *std.Build.Module, target: std.Build.ResolvedTarget) void {
    // Without an SDK this adds nothing, and only a build for that target fails, at the link.
    if (!target.query.isNativeOs()) {
        const result = &target.result;
        if (std.zig.system.darwin.getSdk(b.allocator, b.graph.io, result)) |sdk| {
            const frameworks = b.pathJoin(&.{ sdk, "System/Library/Frameworks" });
            module.addSystemFrameworkPath(.{ .cwd_relative = frameworks });
            module.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "usr/lib" }) });
        }
    }
    module.linkFramework("CoreFoundation", .{ .needed = false, .weak = false });
    module.linkFramework("Security", .{ .needed = false, .weak = false });
}
