//! `daemon/daemon.json`, the file Tachytome reads to see whether the daemon runs.

const std = @import("std");
const atomic_file = @import("atomic_file.zig");
const constants = @import("constants.zig");

const Io = std.Io;

/// Large enough for any status line.
pub const buffer_size = 128;

/// Formats the status JSON into `buf`, `port` is the one the daemon listens on when it does, `is_rendering` whether
/// this machine renders, for itself or for a host.
pub fn format(buf: []u8, pid: u32, port: u16, beat: i64, is_rendering: bool) ![]const u8 {
    return std.fmt.bufPrint(
        buf,
        "{{\"version\":{d},\"pid\":{d},\"port\":{d},\"beat\":{d},\"rendering\":{}}}\n",
        .{ constants.status_version, pid, port, beat, is_rendering },
    );
}

/// Writes the status file through a temp file and a rename, so a reader never sees half of it.
pub fn write(io: Io, dir: Io.Dir, pid: u32, port: u16, beat: i64, is_rendering: bool) !void {
    var buf: [buffer_size]u8 = undefined;
    const json = try format(&buf, pid, port, beat, is_rendering);
    try atomic_file.write(io, dir, constants.status_name, json);
}

/// What `daemon.json` says about a daemon that runs.
pub const Running = struct { pid: u32, is_rendering: bool };

/// Reads `text`, the content of `daemon.json`, null when its `beat` is older than `constants.beat_stale_s` at
/// `now_s`. Unreadable text is not running.
pub fn running(gpa: std.mem.Allocator, text: []const u8, now_s: i64) ?Running {
    // Daemons before 0.0.4 have no `rendering`.
    const Beat = struct { pid: u32, beat: i64, rendering: bool = false };
    var parsed = std.json.parseFromSlice(Beat, gpa, text, .{ .ignore_unknown_fields = true }) catch return null;
    defer parsed.deinit();
    if (now_s - parsed.value.beat > constants.beat_stale_s) return null;
    return .{ .pid = parsed.value.pid, .is_rendering = parsed.value.rendering };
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
    const json = try format(&buf, 4242, constants.default_port, 1_700_000_000, true);
    try std.testing.expectEqualStrings("{\"version\":1,\"pid\":4242,\"port\":23800,\"beat\":1700000000,\"rendering\":true}\n", json);
}

test "write replaces the file and remove deletes it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try write(io, tmp.dir, 1, 5000, 100, true);
    try write(io, tmp.dir, 1, 5000, 102, false);
    var buf: [buffer_size]u8 = undefined;
    const content = try tmp.dir.readFile(io, constants.status_name, &buf);
    try std.testing.expectEqualStrings("{\"version\":1,\"pid\":1,\"port\":5000,\"beat\":102,\"rendering\":false}\n", content);
    try remove(io, tmp.dir);
    try remove(io, tmp.dir);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, constants.status_name, .{}));
}

test "a fresh beat is running and an old one is not" {
    const gpa = std.testing.allocator;
    const text = "{\"version\":1,\"pid\":1,\"port\":5,\"beat\":1000}\n";
    try std.testing.expectEqual(Running{ .pid = 1, .is_rendering = false }, running(gpa, text, 1000));
    try std.testing.expectEqual(Running{ .pid = 1, .is_rendering = false }, running(gpa, text, 1000 + constants.beat_stale_s));
    try std.testing.expectEqual(null, running(gpa, text, 1000 + constants.beat_stale_s + 1));
}

test "unreadable status is not running" {
    try std.testing.expectEqual(null, running(std.testing.allocator, "", 1));
    try std.testing.expectEqual(null, running(std.testing.allocator, "{\"pid\":1}", 1));
}
