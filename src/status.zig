//! `daemon/daemon.json`, the file Tachytome reads to see whether the daemon runs.

const std = @import("std");
const atomic_file = @import("atomic_file.zig");
const constants = @import("constants.zig");

const Io = std.Io;

/// Large enough for any status line.
pub const buffer_size = 128;

/// Formats the status JSON into `buf`, `port` is the one the daemon listens on when it does.
pub fn format(buf: []u8, pid: u32, port: u16, beat: i64) ![]const u8 {
    return std.fmt.bufPrint(
        buf,
        "{{\"version\":{d},\"pid\":{d},\"port\":{d},\"beat\":{d}}}\n",
        .{ constants.status_version, pid, port, beat },
    );
}

/// Writes the status file through a temp file and a rename, so a reader never sees half of it.
pub fn write(io: Io, dir: Io.Dir, pid: u32, port: u16, beat: i64) !void {
    var buf: [buffer_size]u8 = undefined;
    const json = try format(&buf, pid, port, beat);
    try atomic_file.write(io, dir, constants.status_name, json);
}

/// True when `text`, the content of `daemon.json`, has a `beat` that is not older than
/// `constants.beat_stale_s` at `now_s`. Unreadable text is not running.
pub fn isRunning(gpa: std.mem.Allocator, text: []const u8, now_s: i64) bool {
    const Beat = struct { beat: i64 };
    var parsed = std.json.parseFromSlice(Beat, gpa, text, .{ .ignore_unknown_fields = true }) catch return false;
    defer parsed.deinit();
    return now_s - parsed.value.beat <= constants.beat_stale_s;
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
    const json = try format(&buf, 4242, constants.default_port, 1_700_000_000);
    try std.testing.expectEqualStrings("{\"version\":1,\"pid\":4242,\"port\":47231,\"beat\":1700000000}\n", json);
}

test "write replaces the file and remove deletes it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try write(io, tmp.dir, 1, 5000, 100);
    try write(io, tmp.dir, 1, 5000, 102);
    var buf: [buffer_size]u8 = undefined;
    const content = try tmp.dir.readFile(io, constants.status_name, &buf);
    try std.testing.expectEqualStrings("{\"version\":1,\"pid\":1,\"port\":5000,\"beat\":102}\n", content);
    try remove(io, tmp.dir);
    try remove(io, tmp.dir);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, constants.status_name, .{}));
}

test "a fresh beat is running and an old one is not" {
    const gpa = std.testing.allocator;
    const text = "{\"version\":1,\"pid\":1,\"port\":5,\"beat\":1000}\n";
    try std.testing.expect(isRunning(gpa, text, 1000));
    try std.testing.expect(isRunning(gpa, text, 1000 + constants.beat_stale_s));
    try std.testing.expect(!isRunning(gpa, text, 1000 + constants.beat_stale_s + 1));
}

test "unreadable status is not running" {
    try std.testing.expect(!isRunning(std.testing.allocator, "", 1));
    try std.testing.expect(!isRunning(std.testing.allocator, "{\"pid\":1}", 1));
}
