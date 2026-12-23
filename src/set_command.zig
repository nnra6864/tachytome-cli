//! `tachytome set`: shows the options of this machine or changes one, see options.zig.

const std = @import("std");
const builtin = @import("builtin");
const constants = @import("constants.zig");
const inbox = @import("inbox.zig");
const options = @import("options.zig");
const pair_command = @import("pair_command.zig");
const state_dir = @import("state_dir.zig");

const Io = std.Io;

/// The option to set, null to show them all.
pub const Wish = ?struct { name: []const u8, value: []const u8 };

/// Runs the command, returns the exit code. A running daemon applies it within a moment.
pub fn run(init: std.process.Init, wish: Wish) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const state = try state_dir.resolve(arena, builtin.os.tag, init.environ_map);
    const daemon_path = try Io.Dir.path.join(arena, &.{ state, constants.daemon_dir_name });
    try Io.Dir.cwd().createDirPath(io, daemon_path);
    var dir = try Io.Dir.cwd().openDir(io, daemon_path, .{});
    defer dir.close(io);
    var current = options.read(io, dir);
    const change = wish orelse {
        for (options.values(current)) |value| try say(init, "{s} {s}  ({s})\n", .{ value.name, value.text, value.choices });
        return 0;
    };
    options.set(&current, change.name, change.value) catch |e| {
        for (options.values(current)) |value| {
            if (e == error.BadName or std.mem.eql(u8, value.name, change.name)) try say(init, "tachytome set {s} {s}\n", .{ value.name, value.choices });
        }
        return 1;
    };
    try options.write(io, dir, current);
    if (pair_command.daemonRuns(io, init.gpa, dir)) {
        var in_dir = try dir.openDir(io, constants.in_dir_name, .{});
        defer in_dir.close(io);
        try inbox.write(io, init.gpa, in_dir, Io.Clock.real.now(io).toMilliseconds(), pair_command.ownPid(), .{ .type = "options" });
    }
    try say(init, "{s} is {s}\n", .{ change.name, change.value });
    return 0;
}

fn say(init: std.process.Init, comptime fmt: []const u8, args: anytype) !void {
    try Io.File.stdout().writeStreamingAll(init.io, try std.fmt.allocPrint(init.arena.allocator(), fmt, args));
}
