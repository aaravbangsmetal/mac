const std = @import("std");
const builtin = @import("builtin");

pub fn build(b: *std.Build) void {
    // Match the Swift package's deployment floor when building on a newer Mac.
    const default_target: std.Target.Query = if (builtin.os.tag == .macos)
        .{ .os_version_min = .{ .semver = .{ .major = 26, .minor = 0, .patch = 0 } } }
    else
        .{};
    const target = b.standardTargetOptions(.{ .default_target = default_target });
    const optimize = b.standardOptimizeOption(.{});
    const session_ext = b.dependency("mac_session_ext", .{
        .target = target,
        .optimize = optimize,
    }).module("session_ext");
    const cli_routes = b.dependency("cli_routes", .{
        .target = target,
        .optimize = optimize,
    }).module("cli_routes");

    const mod = b.addModule("maccore", .{
        .root_source_file = b.path("src/abi.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "session_ext", .module = session_ext },
            .{ .name = "cli_routes", .module = cli_routes },
        },
    });

    const lib = b.addLibrary(.{
        .name = "maccore",
        .linkage = .static,
        .root_module = mod,
    });
    b.installArtifact(lib);

    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "session_ext", .module = session_ext },
            .{ .name = "cli_routes", .module = cli_routes },
        },
    });
    const tests = b.addTest(.{
        .root_module = test_mod,
    });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run the engine tests");
    test_step.dependOn(&run_tests.step);
}
