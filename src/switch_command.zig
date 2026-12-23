//! The commands that switch something: `tachytome remote on|off`, `pause`, `pause-when-done` and `resume`. They ask
//! the running daemon, or store it for the next one. Remote on also asks about the firewall.

const std = @import("std");
const builtin = @import("builtin");
const constants = @import("constants.zig");
const firewall = @import("firewall.zig");
const inbox = @import("inbox.zig");
const pair_command = @import("pair_command.zig");
const pausing = @import("pausing.zig");
const state_dir = @import("state_dir.zig");
const switch_file = @import("switch_file.zig");

const Io = std.Io;

/// What to switch, and to what.
pub const Wish = union(enum) {
    remote: bool,
    pause: pausing.Mode,

    fn text(wish: Wish) []const u8 {
        return switch (wish) {
            .remote => |on| if (on) "Remote is on\n" else "Remote is off\n",
            .pause => |mode| switch (mode) {
                .off => "Resumed\n",
                .when_done => "Paused once its render is done\n",
                .on => "Paused\n",
            },
        };
    }

    fn ask(wish: Wish, io: Io, in_dir: Io.Dir, unix_ms: i64, pid: u32) !void {
        switch (wish) {
            .remote => |on| try inbox.writeRemote(io, in_dir, unix_ms, pid, on),
            .pause => |mode| try inbox.writePause(io, in_dir, unix_ms, pid, mode),
        }
    }

    fn store(wish: Wish, io: Io, dir: Io.Dir) !void {
        switch (wish) {
            .remote => |on| try switch_file.write(io, dir, constants.remote_name, on),
            .pause => |mode| try switch_file.write(io, dir, constants.pause_name, mode != .off),
        }
    }
};

/// Runs the command, returns the exit code. A running daemon applies it within a moment.
pub fn run(init: std.process.Init, wish: Wish) !u8 {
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
        try wish.ask(io, in_dir, Io.Clock.real.now(io).toMilliseconds(), pair_command.ownPid());
    } else {
        try wish.store(io, dir);
    }
    try Io.File.stdout().writeStreamingAll(io, wish.text());
    if (wish == .remote and wish.remote) try firewall.offer(io, gpa, dir, init.environ_map.get(constants.port_env));
    return 0;
}
