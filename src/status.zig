//! `daemon/daemon.json`, the file Tachytome reads to see whether the daemon runs.

const std = @import("std");
const atomic_file = @import("atomic_file.zig");
const constants = @import("constants.zig");
const pausing = @import("pausing.zig");
const own_version = @import("version.zig");

const Io = std.Io;

/// Large enough for any status line.
pub const buffer_size = 256;

/// What this machine is doing.
pub const Doing = struct {
    /// It renders, for itself or for a host.
    is_rendering: bool = false,
    /// It renders for a host.
    has_guest: bool = false,
    pause: pausing.Mode = .off,
    is_queue_paused: bool = false,
};

/// Formats the status JSON into `buf`, `port` is the one the daemon listens on when it does.
pub fn format(buf: []u8, pid: u32, port: u16, beat: i64, doing: Doing) ![]const u8 {
    return std.fmt.bufPrint(
        buf,
        "{{\"version\":{d},\"pid\":{d},\"port\":{d},\"beat\":{d},\"rendering\":{},\"guest\":{},\"pause\":\"{t}\",\"queue_paused\":{},\"release\":\"{s}\"}}\n",
        .{ constants.status_version, pid, port, beat, doing.is_rendering, doing.has_guest, doing.pause, doing.is_queue_paused, own_version.current },
    );
}

/// Writes the status file through a temp file and a rename, so a reader never sees half of it.
pub fn write(io: Io, dir: Io.Dir, pid: u32, port: u16, beat: i64, doing: Doing) !void {
    var buf: [buffer_size]u8 = undefined;
    const json = try format(&buf, pid, port, beat, doing);
    try atomic_file.write(io, dir, constants.status_name, json);
}

/// What `daemon.json` says about a daemon that runs.
pub const Running = struct {
    pid: u32,
    doing: Doing = .{},
    release_buffer: [release_max_bytes]u8 = @splat(0),

    /// Its version, empty before 0.0.7.
    pub fn release(known: *const Running) []const u8 {
        return std.mem.sliceTo(&known.release_buffer, 0);
    }
};

const release_max_bytes = 32;

/// Reads `text`, the content of `daemon.json`, null when its `beat` is older than `constants.beat_stale_s` at
/// `now_s`. Unreadable text is not running.
pub fn running(gpa: std.mem.Allocator, text: []const u8, now_s: i64) ?Running {
    // Daemons before 0.0.4 have no `rendering`, before 0.0.7 none of what follows it.
    const Beat = struct { pid: u32, beat: i64, rendering: bool = false, guest: bool = false, pause: pausing.Mode = .off, queue_paused: bool = false, release: []const u8 = "" };
    var parsed = std.json.parseFromSlice(Beat, gpa, text, .{ .ignore_unknown_fields = true }) catch return null;
    defer parsed.deinit();
    if (now_s - parsed.value.beat > constants.beat_stale_s) return null;
    var found: Running = .{ .pid = parsed.value.pid, .doing = .{ .is_rendering = parsed.value.rendering, .has_guest = parsed.value.guest, .pause = parsed.value.pause, .is_queue_paused = parsed.value.queue_paused } };
    const length = @min(parsed.value.release.len, release_max_bytes);
    @memcpy(found.release_buffer[0..length], parsed.value.release[0..length]);
    return found;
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
    const json = try format(&buf, 4242, constants.default_port, 1_700_000_000, .{ .is_rendering = true, .has_guest = true, .pause = .when_done, .is_queue_paused = true });
    try std.testing.expectEqualStrings("{\"version\":1,\"pid\":4242,\"port\":23800,\"beat\":1700000000,\"rendering\":true,\"guest\":true,\"pause\":\"when_done\",\"queue_paused\":true,\"release\":\"" ++ own_version.current ++ "\"}\n", json);
    const read = running(std.testing.allocator, json, 1_700_000_000).?;
    try std.testing.expectEqual(4242, read.pid);
    try std.testing.expectEqual(Doing{ .is_rendering = true, .has_guest = true, .pause = .when_done, .is_queue_paused = true }, read.doing);
    try std.testing.expectEqualStrings(own_version.current, read.release());
    _ = try format(&buf, std.math.maxInt(u32), std.math.maxInt(u16), std.math.maxInt(i64), .{ .pause = .when_done });
}

test "write replaces the file and remove deletes it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try write(io, tmp.dir, 1, 5000, 100, .{ .is_rendering = true });
    try write(io, tmp.dir, 1, 5000, 102, .{});
    var buf: [buffer_size]u8 = undefined;
    const content = try tmp.dir.readFile(io, constants.status_name, &buf);
    try std.testing.expectEqualStrings("{\"version\":1,\"pid\":1,\"port\":5000,\"beat\":102,\"rendering\":false,\"guest\":false,\"pause\":\"off\",\"queue_paused\":false,\"release\":\"" ++ own_version.current ++ "\"}\n", content);
    try remove(io, tmp.dir);
    try remove(io, tmp.dir);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, constants.status_name, .{}));
}

test "a fresh beat is running and an old one is not" {
    const gpa = std.testing.allocator;
    const text = "{\"version\":1,\"pid\":1,\"port\":5,\"beat\":1000}\n";
    try std.testing.expectEqual(Running{ .pid = 1 }, running(gpa, text, 1000));
    try std.testing.expectEqual(Running{ .pid = 1 }, running(gpa, text, 1000 + constants.beat_stale_s));
    try std.testing.expectEqual(null, running(gpa, text, 1000 + constants.beat_stale_s + 1));
}

test "unreadable status is not running" {
    try std.testing.expectEqual(null, running(std.testing.allocator, "", 1));
    try std.testing.expectEqual(null, running(std.testing.allocator, "{\"pid\":1}", 1));
}
