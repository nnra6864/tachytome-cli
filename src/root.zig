//! Runs a shell script as root, through sudo when needed. Not on Windows.

const std = @import("std");
const builtin = @import("builtin");

const Io = std.Io;

const args_max = 4;

/// Runs `script` with `args` as `$1` and up, at most 4. False when it failed, or there is no sudo, which asks for
/// the password on this terminal.
pub fn run(io: Io, script: []const u8, args: []const []const u8) bool {
    var argv: [5 + args_max][]const u8 = undefined;
    const start = [_][]const u8{ "sudo", "sh", "-c", script, "sh" };
    @memcpy(argv[0..start.len], &start);
    @memcpy(argv[start.len..][0..args.len], args);
    const from: usize = if (isRoot()) 1 else 0;
    var child = std.process.spawn(io, .{ .argv = argv[from .. start.len + args.len] }) catch return false;
    const term = child.wait(io) catch return false;
    return term.success();
}

fn isRoot() bool {
    return if (builtin.os.tag == .linux) std.os.linux.geteuid() == 0 else std.c.geteuid() == 0;
}
