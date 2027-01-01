const std = @import("std");
const zon = @import("build.zig.zon");

/// What a release has a binary for, named `tachytome-<os>-<arch>`.
const release_targets = [_]std.Target.Query{
    .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .musl },
    .{ .cpu_arch = .aarch64, .os_tag = .linux, .abi = .musl },
    .{ .cpu_arch = .x86_64, .os_tag = .windows },
    .{ .cpu_arch = .aarch64, .os_tag = .windows },
    .{ .cpu_arch = .x86_64, .os_tag = .macos },
    .{ .cpu_arch = .aarch64, .os_tag = .macos },
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const exe = addDaemon(b, target, optimize, null);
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

    const release_step = b.step("release", "Build the binaries of a release into zig-out/release");
    for (release_targets) |query| {
        const daemon = addDaemon(b, b.resolveTargetQuery(query), .ReleaseSafe, true);
        const install = b.addInstallArtifact(daemon, .{
            .dest_dir = .{ .override = .{ .custom = "release" } },
            .dest_sub_path = b.fmt("tachytome-{t}-{t}{s}", .{ query.os_tag.?, query.cpu_arch.?, if (query.os_tag == .windows) ".exe" else "" }),
            .pdb_dir = .disabled,
        });
        release_step.dependOn(&install.step);
    }
}

fn addLua(b: *std.Build, module: *std.Build.Module, os_tag: std.Target.Os.Tag) void {
    module.addCSourceFiles(.{
        .root = b.path("vendor/lua"),
        .files = &.{
            "lapi.c",     "lauxlib.c", "lbaselib.c", "lbitlib.c", "lcode.c",    "lcorolib.c", "lctype.c",  "ldblib.c",
            "ldebug.c",   "ldo.c",     "ldump.c",    "lfunc.c",   "lgc.c",      "linit.c",    "liolib.c",  "llex.c",
            "lmathlib.c", "lmem.c",    "loadlib.c",  "lobject.c", "lopcodes.c", "loslib.c",   "lparser.c", "lstate.c",
            "lstring.c",  "lstrlib.c", "ltable.c",   "ltablib.c", "ltm.c",      "lundump.c",  "lvm.c",     "lzio.c",
        },
        // Its C relies on things the sanitizer stops at.
        .flags = if (os_tag == .windows) &.{ "-DLUA_COMPAT_ALL", "-fno-sanitize=undefined" } else &.{ "-DLUA_COMPAT_ALL", "-DLUA_USE_POSIX", "-fno-sanitize=undefined" },
    });
}

fn addDaemon(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, strip: ?bool) *std.Build.Step.Compile {
    const exe = b.addExecutable(.{
        .name = "tachytome",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .link_libc = true,
        }),
        // Lets Lua open files with any name on Windows.
        .win32_manifest = b.path("tachytome.manifest"),
    });
    exe.root_module.addImport("lua_files", b.createModule(.{ .root_source_file = b.path("lua/files.zig") }));
    addLua(b, exe.root_module, target.result.os.tag);
    const options = b.addOptions();
    options.addOption([]const u8, "version", zon.version);
    exe.root_module.addOptions("build_options", options);
    if (target.result.os.tag == .windows) exe.subsystem = .windows;
    return exe;
}
