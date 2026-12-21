//! `daemon/daemon.json`, the file Tachytome reads to see whether the daemon runs.

const std = @import("std");
const constants = @import("constants.zig");

const Io = std.Io;

/// Large enough for any status line.
pub const buffer_size = 128;

/// Formats the status JSON into `buf`.
pub fn format(buf: []u8, pid: u32, beat: i64) ![]const u8 {
    return std.fmt.bufPrint(
        buf,
        "{{\"version\":{d},\"pid\":{d},\"port\":{d},\"beat\":{d}}}\n",
        .{ constants.status_version, pid, constants.default_port, beat },
    );
}

/// Writes the status file through a temp file and a rename, so a reader never sees half of it.
pub fn write(io: Io, dir: Io.Dir, pid: u32, beat: i64) !void {
    var buf: [buffer_size]u8 = undefined;
    const json = try format(&buf, pid, beat);
    var atomic = try dir.createFileAtomic(io, constants.status_name, .{ .replace = true });
    defer atomic.deinit(io);
    var writer_buf: [buffer_size]u8 = undefined;
    var file_writer = atomic.file.writer(io, &writer_buf);
    file_writer.interface.writeAll(json) catch return file_writer.err orelse error.WriteFailed;
    file_writer.interface.flush() catch return file_writer.err orelse error.WriteFailed;
    try atomic.replace(io);
}

/// Removes the status file, a missing file is fine.
pub fn remove(io: Io, dir: Io.Dir) !void {
    dir.deleteFile(io, constants.status_name) catch |e| switch (e) {
        error.FileNotFound => {},
        else => return e,
    };
}

test "format gives the documented fields" {
    var buf: [buffer_size]u8 = undefined;
    const json = try format(&buf, 4242, 1_700_000_000);
    try std.testing.expectEqualStrings("{\"version\":1,\"pid\":4242,\"port\":47231,\"beat\":1700000000}\n", json);
}

test "write replaces the file and remove deletes it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try write(io, tmp.dir, 1, 100);
    try write(io, tmp.dir, 1, 102);
    var buf: [buffer_size]u8 = undefined;
    const content = try tmp.dir.readFile(io, constants.status_name, &buf);
    try std.testing.expectEqualStrings("{\"version\":1,\"pid\":1,\"port\":47231,\"beat\":102}\n", content);
    try remove(io, tmp.dir);
    try remove(io, tmp.dir);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, constants.status_name, .{}));
}
