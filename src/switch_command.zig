//! The commands that switch something: `tachytome remote on|off`, `farm on|off`, `pause`, `pause-when-done`,
//! `resume`, `pause-queue` and `resume-queue`. They ask the running daemon, or store it for the next one. Remote on also asks about the firewall.

const std = @import("std");
const builtin = @import("builtin");
const constants = @import("constants.zig");
const device_list = @import("device_list.zig");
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
    farm: bool,
    pause: pausing.Mode,
    queue: enum { paused, running },

    fn text(wish: Wish) []const u8 {
        return switch (wish) {
            .remote => |on| if (on) "Remote is on\n" else "Remote is off\n",
            .farm => |on| if (on) "This machine is a farm\n" else "This machine is no farm\n",
            .pause => |mode| switch (mode) {
                .off => "Resumed\n",
                .when_done => "Paused once its render is done\n",
                .on => "Paused\n",
            },
            .queue => |state| if (state == .paused) "Queue paused\n" else "Queue resumed\n",
        };
    }

    fn ask(wish: Wish, io: Io, gpa: std.mem.Allocator, in_dir: Io.Dir, unix_ms: i64, pid: u32) !void {
        switch (wish) {
            .remote => |on| try inbox.writeRemote(io, in_dir, unix_ms, pid, on),
            .farm => |on| try inbox.write(io, gpa, in_dir, unix_ms, pid, .{ .type = "farm", .on = on }),
            .pause => |mode| try inbox.writePause(io, in_dir, unix_ms, pid, mode),
            .queue => |state| try inbox.write(io, gpa, in_dir, unix_ms, pid, .{ .type = if (state == .paused) "queue_pause" else "queue_resume" }),
        }
    }

    fn store(wish: Wish, io: Io, dir: Io.Dir) !void {
        switch (wish) {
            .remote => |on| try switch_file.write(io, dir, constants.remote_name, on),
            .farm => |on| try switch_file.write(io, dir, constants.farm_name, on),
            .pause => |mode| try switch_file.write(io, dir, constants.pause_name, mode != .off),
            // It is part of `queue.json`, so the next daemon has to do it.
            .queue => unreachable,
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
    if (wish == .queue or pair_command.daemonRuns(io, gpa, dir)) {
        try dir.createDirPath(io, constants.in_dir_name);
        var in_dir = try dir.openDir(io, constants.in_dir_name, .{});
        defer in_dir.close(io);
        try wish.ask(io, gpa, in_dir, Io.Clock.real.now(io).toMilliseconds(), pair_command.ownPid());
    } else {
        try wish.store(io, dir);
    }
    try Io.File.stdout().writeStreamingAll(io, wish.text());
    if (wish == .farm and wish.farm and isAlone(init, state)) {
        try Io.File.stdout().writeStreamingAll(io, "It has no devices yet, add them with: tachytome add <address> <code>\n");
    }
    if (wish == .farm and wish.farm and !switch_file.read(io, dir, constants.remote_name)) {
        try Io.File.stdout().writeStreamingAll(io, "Remote is off, turn it on with: tachytome remote on\n");
    }
    if (wish == .remote and wish.remote) try firewall.offer(io, gpa, dir, init.environ_map.get(constants.port_env));
    return 0;
}

/// Whether only this machine is in the device list.
fn isAlone(init: std.process.Init, state: []const u8) bool {
    var dir = Io.Dir.cwd().openDir(init.io, state, .{}) catch return false;
    defer dir.close(init.io);
    const list = device_list.read(init.arena.allocator(), init.io, dir) catch return false;
    return list.len < 2;
}
