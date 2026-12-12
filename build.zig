const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseSafe });

    const module = b.createModule(.{
        .root_source_file = b.path("compiler/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .link_libcpp = true,
    });
    module.addIncludePath(b.path("compiler/backend"));
    module.addCSourceFiles(.{
        .root = b.path("compiler/backend"),
        .files = &.{ "emit.cpp", "pe.cpp" },
        .flags = &.{ "-std=c++17", "-Wall", "-Wextra" },
    });

    const exe = b.addExecutable(.{ .name = "xminus", .root_module = module });
    b.installArtifact(exe);

    // `zig build test` compiles every program in tests/ and runs the result.
    const runner = b.addExecutable(.{
        .name = "xminus-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/runner.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_tests = b.addRunArtifact(runner);
    run_tests.addArtifactArg(exe);
    run_tests.addDirectoryArg(b.path("tests"));
    run_tests.addDirectoryArg(b.path("examples"));
    run_tests.has_side_effects = true;
    b.step("test", "Compile and run the test programs").dependOn(&run_tests.step);
}
