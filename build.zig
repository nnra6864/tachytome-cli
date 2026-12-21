const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const exe = b.addExecutable(.{
        .name = "tachytome",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    if (target.result.os.tag == .windows) exe.subsystem = .windows;
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run the daemon");
    run_step.dependOn(&run_cmd.step);

    const filters = b.option([]const []const u8, "test-filter", "Only run tests whose name contains this, can be repeated") orelse &.{};
    const exe_tests = b.addTest(.{ .root_module = exe.root_module, .filters = filters });
    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&b.addRunArtifact(exe_tests).step);

    const options = b.addOptions();
    options.addOptionPath("daemon_path", exe.getEmittedBin());
    const itest_module = b.createModule(.{
        .root_source_file = b.path("itest/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    itest_module.addOptions("build_options", options);
    const itest = b.addTest(.{ .root_module = itest_module, .filters = filters });
    const itest_step = b.step("itest", "Run end-to-end tests of the built daemon, needs ffmpeg on PATH");
    itest_step.dependOn(&b.addRunArtifact(itest).step);
}
