const std = @import("std");
const host = @import("builtin");

pub fn build(b: *std.Build) void {
    // The helper is macOS-only. Defaulting the target to aarch64-macos lets
    // `zig build` on any host cross-compile a valid artifact.
    const target = b.standardTargetOptions(.{
        .default_target = .{ .os_tag = .macos, .cpu_arch = .aarch64 },
    });
    const optimize = b.standardOptimizeOption(.{
        .preferred_optimize_mode = .ReleaseSmall,
    });

    const exe = b.addExecutable(.{
        .name = "typora-helper",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = optimize != .Debug,
        }),
    });
    b.installArtifact(exe);

    // Tests always run on the host, so they can be run from Windows/Linux while
    // developing, even when building for macOS. Hosts without POSIX sockets
    // only get the portable subset.
    const tests_root = if (host.os.tag == .macos) "src/tests.zig" else "src/tests.portable.zig";

    const unit_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path(tests_root),
            .target = b.graph.host,
        }),
    });
    const run_unit_tests = b.addRunArtifact(unit_tests);

    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_unit_tests.step);
}
