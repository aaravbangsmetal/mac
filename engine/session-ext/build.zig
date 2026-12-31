const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The module the engine imports as `session_ext`.
    const mod = b.addModule("session_ext", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // `zig build` compiles the module. It stays in the cache; no artifact is
    // installed and nothing links libc.
    const check_lib = b.addLibrary(.{
        .linkage = .static,
        .name = "session_ext",
        .root_module = mod,
    });
    b.getInstallStep().dependOn(&check_lib.step);

    // `zig build test` runs every test in the module.
    const mod_tests = b.addTest(.{
        .root_module = mod,
    });
    const run_mod_tests = b.addRunArtifact(mod_tests);
    const test_step = b.step("test", "Run session-ext tests");
    test_step.dependOn(&run_mod_tests.step);
}
