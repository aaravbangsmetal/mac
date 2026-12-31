const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The engine imports this package by module name ("cli_routes"); nothing
    // is linked or installed as a C library.
    const mod = b.addModule("cli_routes", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // `zig build` compiles the library module so type errors surface without
    // producing an installed artifact.
    const lib = b.addLibrary(.{
        .name = "cli_routes",
        .linkage = .static,
        .root_module = mod,
    });
    b.getInstallStep().dependOn(&lib.step);

    const tests = b.addTest(.{
        .root_module = mod,
    });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run all cli-routes tests");
    test_step.dependOn(&run_tests.step);
}
