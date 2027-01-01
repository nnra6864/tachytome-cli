//! Puts a finished render where it belongs.

const std = @import("std");
const log = @import("log.zig");
const recovery = @import("recovery.zig");
const trashing = @import("trashing.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Io = std.Io;

/// What became of it.
pub const Outcome = union(enum) {
    placed: struct {
        size: u64,
        /// The file that was there before is in the trash.
        trashed: bool,
    },
    /// Only the output is there, a daemon that died moved it, or something else made it.
    was_there: u64,
    /// Neither is there.
    gone,
    /// It can't be moved and stays where it is.
    stuck: anyerror,
};

/// Moves `temp` to `output`, across drives too. What is there goes to the trash with `tool`, or is replaced without
/// one.
pub fn place(gpa: Allocator, io: Io, temp: []const u8, output: []const u8, tool: ?[]const u8) Outcome {
    const cwd = Dir.cwd();
    const size = sizeOf(io, temp) catch |e| {
        if (e != error.FileNotFound) return .{ .stuck = e };
        return if (sizeOf(io, output)) |old| .{ .was_there = old } else |_| .gone;
    };
    var trashed = false;
    if (tool) |name| {
        if (sizeOf(io, output)) |_| {
            if (!trashing.trash(gpa, io, name, output)) return .{ .stuck = error.CannotTrashOldOutput };
            trashed = true;
        } else |_| {}
    }
    cwd.rename(temp, cwd, output, io) catch |e| {
        if (e != error.CrossDevice) return .{ .stuck = e };
        cwd.copyFile(temp, cwd, output, io, .{}) catch |copy_error| return .{ .stuck = copy_error };
        recovery.deleteFile(io, temp);
    };
    log.info("moved {s} to {s}", .{ temp, output });
    return .{ .placed = .{ .size = size, .trashed = trashed } };
}

fn sizeOf(io: Io, path: []const u8) !u64 {
    return (try Dir.cwd().statFile(io, path, .{})).size;
}

test "a render is moved to its output, over an old one, and stays when it can't be" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);
    const temp = try Dir.path.join(gpa, &.{ dir, "temp" });
    defer gpa.free(temp);
    const output = try Dir.path.join(gpa, &.{ dir, "out" });
    defer gpa.free(output);
    const nowhere = try Dir.path.join(gpa, &.{ dir, "no", "out" });
    defer gpa.free(nowhere);
    const is_posix = @import("builtin").os.tag != .windows and @import("builtin").os.tag != .macos;

    try std.testing.expectEqual(Outcome.gone, place(gpa, io, temp, output, null));
    try tmp.dir.writeFile(io, .{ .sub_path = "temp", .data = "new" });
    try std.testing.expectEqual(Outcome{ .stuck = error.FileNotFound }, place(gpa, io, temp, nowhere, null));
    try tmp.dir.writeFile(io, .{ .sub_path = "out", .data = "older" });
    if (is_posix) try std.testing.expectEqual(Outcome{ .stuck = error.CannotTrashOldOutput }, place(gpa, io, temp, output, "false"));
    _ = try tmp.dir.statFile(io, "temp", .{});

    try std.testing.expectEqual(Outcome{ .placed = .{ .size = 3, .trashed = false } }, place(gpa, io, temp, output, null));
    var buf: [8]u8 = undefined;
    try std.testing.expectEqualStrings("new", try tmp.dir.readFile(io, "out", &buf));
    try std.testing.expectEqual(Outcome{ .was_there = 3 }, place(gpa, io, temp, output, null));

    if (!is_posix) return;
    try tmp.dir.writeFile(io, .{ .sub_path = "temp", .data = "newest" });
    try std.testing.expectEqual(Outcome{ .placed = .{ .size = 6, .trashed = true } }, place(gpa, io, temp, output, "rm"));
}
