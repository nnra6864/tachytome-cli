//! `tachytome remote on|off`: asks the running daemon, or stores it for the next one. On also asks about the firewall.

const std = @import("std");
const builtin = @import("builtin");
const constants = @import("constants.zig");
const firewall = @import("firewall.zig");
const inbox = @import("inbox.zig");
const pair_command = @import("pair_command.zig");
const remote = @import("remote.zig");
const state_dir = @import("state_dir.zig");

const Io = std.Io;

/// Runs the command, returns the exit code. A running daemon applies it within a moment.
pub fn run(init: std.process.Init, on: bool) !u8 {
    const io = init.io;
    const gpa = init.gpa;
    const state = try state_dir.resolve(gpa, builtin.os.tag, init.environ_map);
    defer gpa.free(state);
    const daemon_path = try std.fmt.allocPrint(gpa, "{s}{c}{s}", .{ state, Io.Dir.path.sep, constants.daemon_dir_name });
    defer gpa.free(daemon_path);
    try Io.Dir.cwd().createDirPath(io, daemon_path);
    var dir = try Io.Dir.cwd().openDir(io, daemon_path, .{});
    defer dir.close(io);
    if (pair_command.daemonRuns(io, gpa, dir)) {
        var in_dir = try dir.openDir(io, constants.in_dir_name, .{});
        defer in_dir.close(io);
        try inbox.writeRemote(io, in_dir, Io.Clock.real.now(io).toMilliseconds(), pair_command.ownPid(), on);
    } else {
        try remote.write(io, dir, on);
    }
    try Io.File.stdout().writeStreamingAll(io, if (on) "Remote is on\n" else "Remote is off\n");
    if (on) try firewall.offer(io, gpa, dir, init.environ_map.get(constants.port_env));
    return 0;
}
