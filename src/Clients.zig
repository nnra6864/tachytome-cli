//! The mpv clients on this machine. One is alive while `clients/<number>` exists and was touched lately. The number
//! is only told apart from others, see Requests in doc/DESIGN.md, so a `pid` here isn't always one of a process.

const std = @import("std");
const constants = @import("constants.zig");

const Clients = @This();
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// A client that said hello.
pub const Hello = struct {
    pid: u32,
    ffmpeg: []u8,
};

alive: std.ArrayList(u32) = .empty,
hellos: std.ArrayList(Hello) = .empty,

/// Frees everything.
pub fn deinit(c: *Clients, gpa: Allocator) void {
    for (c.hellos.items) |entry| gpa.free(entry.ffmpeg);
    c.hellos.deinit(gpa);
    c.alive.deinit(gpa);
    c.* = undefined;
}

/// Remembers the ffmpeg program `pid` builds commands for, a second hello replaces the first.
/// The newest hello is last in `hellos`.
pub fn hello(c: *Clients, gpa: Allocator, pid: u32, ffmpeg: []const u8) Allocator.Error!void {
    const copy = try gpa.dupe(u8, ffmpeg);
    errdefer gpa.free(copy);
    try c.hellos.ensureUnusedCapacity(gpa, 1);
    for (c.hellos.items, 0..) |entry, i| {
        if (entry.pid != pid) continue;
        gpa.free(c.hellos.orderedRemove(i).ffmpeg);
        break;
    }
    c.hellos.appendAssumeCapacity(.{ .pid = pid, .ffmpeg = copy });
}

/// The ffmpeg program of the client that said hello last.
pub fn newestFfmpeg(c: *const Clients) ?[]const u8 {
    if (c.hellos.items.len == 0) return null;
    return c.hellos.items[c.hellos.items.len - 1].ffmpeg;
}

/// The ffmpeg program `pid` said hello with.
pub fn ffmpegOf(c: *const Clients, pid: u32) ?[]const u8 {
    for (c.hellos.items) |entry| {
        if (entry.pid == pid) return entry.ffmpeg;
    }
    return null;
}

/// True when `pid` was alive at the last `refresh`.
pub fn isAlive(c: *const Clients, pid: u32) bool {
    return std.mem.indexOfScalar(u32, c.alive.items, pid) != null;
}

/// Reads `dir`, the `clients` folder, and keeps the pids touched less than `constants.client_stale_ms` before
/// `now_ms` (unix milliseconds). A client that is no longer alive is forgotten with its hello.
pub fn refresh(c: *Clients, gpa: Allocator, io: Io, dir: Io.Dir, now_ms: i64) !void {
    c.alive.clearRetainingCapacity();
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const pid = std.fmt.parseInt(u32, entry.name, 10) catch continue;
        const stat = dir.statFile(io, entry.name, .{}) catch |e| switch (e) {
            error.FileNotFound => continue,
            else => return e,
        };
        if (isFresh(stat.mtime.toMilliseconds(), now_ms)) try c.alive.append(gpa, pid);
    }
    var i: usize = 0;
    while (i < c.hellos.items.len) {
        if (c.isAlive(c.hellos.items[i].pid)) {
            i += 1;
            continue;
        }
        gpa.free(c.hellos.orderedRemove(i).ffmpeg);
    }
}

/// True when a file touched at `mtime_ms` still counts at `now_ms`.
pub fn isFresh(mtime_ms: i64, now_ms: i64) bool {
    return now_ms - mtime_ms < constants.client_stale_ms;
}

fn touch(dir: Io.Dir, io: Io, name: []const u8, mtime_ms: i64) !void {
    try dir.writeFile(io, .{ .sub_path = name, .data = "" });
    try dir.setTimestamps(io, name, .{ .modify_timestamp = .{ .new = .fromNanoseconds(@as(i96, mtime_ms) * std.time.ns_per_ms) } });
}

test "a client is alive for just under 15 seconds after its file was touched" {
    try std.testing.expect(isFresh(1_000_000, 1_000_000));
    try std.testing.expect(isFresh(1_000_000, 1_014_999));
    try std.testing.expect(!isFresh(1_000_000, 1_015_000));
}

test "refresh keeps fresh pid files and ignores stale and other names" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const now: i64 = 1_700_000_000_000;
    try touch(tmp.dir, io, "100", now - 1000);
    try touch(tmp.dir, io, "200", now - 14_000);
    try touch(tmp.dir, io, "300", now - 16_000);
    try touch(tmp.dir, io, "notes", now);
    try touch(tmp.dir, io, "400.tmp", now);
    var c: Clients = .{};
    defer c.deinit(gpa);
    try c.refresh(gpa, io, tmp.dir, now);
    try std.testing.expectEqual(@as(usize, 2), c.alive.items.len);
    try std.testing.expect(c.isAlive(100));
    try std.testing.expect(c.isAlive(200));
    try std.testing.expect(!c.isAlive(300));
}

test "a client goes away when its file stops being touched or is deleted" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const now: i64 = 1_700_000_000_000;
    try touch(tmp.dir, io, "100", now);
    try touch(tmp.dir, io, "200", now);
    var c: Clients = .{};
    defer c.deinit(gpa);
    try c.hello(gpa, 100, "ffmpeg");
    try c.hello(gpa, 200, "/opt/ffmpeg");
    try c.refresh(gpa, io, tmp.dir, now + 5000);
    try std.testing.expect(c.isAlive(100) and c.isAlive(200));
    try touch(tmp.dir, io, "100", now + 10_000);
    try c.refresh(gpa, io, tmp.dir, now + 20_000);
    try std.testing.expect(c.isAlive(100));
    try std.testing.expect(!c.isAlive(200));
    try std.testing.expectEqual(@as(?[]const u8, null), c.ffmpegOf(200));
    try tmp.dir.deleteFile(io, "100");
    try c.refresh(gpa, io, tmp.dir, now + 20_000);
    try std.testing.expectEqual(@as(usize, 0), c.alive.items.len);
    try std.testing.expectEqual(@as(usize, 0), c.hellos.items.len);
}

test "hello stores the ffmpeg program and a second hello replaces it" {
    const gpa = std.testing.allocator;
    var c: Clients = .{};
    defer c.deinit(gpa);
    try c.hello(gpa, 5, "ffmpeg");
    try c.hello(gpa, 6, "other");
    try c.hello(gpa, 5, "/usr/bin/ffmpeg");
    try std.testing.expectEqualStrings("/usr/bin/ffmpeg", c.ffmpegOf(5).?);
    try std.testing.expectEqualStrings("other", c.ffmpegOf(6).?);
    try std.testing.expectEqual(@as(usize, 2), c.hellos.items.len);
}

test "the newest hello decides the program, also when an older client says hello again" {
    const gpa = std.testing.allocator;
    var c: Clients = .{};
    defer c.deinit(gpa);
    try std.testing.expectEqual(@as(?[]const u8, null), c.newestFfmpeg());
    try c.hello(gpa, 5, "first");
    try c.hello(gpa, 6, "second");
    try std.testing.expectEqualStrings("second", c.newestFfmpeg().?);
    try c.hello(gpa, 5, "again");
    try std.testing.expectEqualStrings("again", c.newestFfmpeg().?);
    try std.testing.expectEqualStrings("second", c.ffmpegOf(6).?);
    try std.testing.expectEqual(@as(usize, 2), c.hellos.items.len);
}

test "the newest hello falls back to the one before when its client is gone" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const now: i64 = 1_700_000_000_000;
    try touch(tmp.dir, io, "100", now);
    try touch(tmp.dir, io, "200", now);
    var c: Clients = .{};
    defer c.deinit(gpa);
    try c.hello(gpa, 100, "older");
    try c.hello(gpa, 200, "newer");
    try c.refresh(gpa, io, tmp.dir, now);
    try std.testing.expectEqualStrings("newer", c.newestFfmpeg().?);
    try tmp.dir.deleteFile(io, "200");
    try c.refresh(gpa, io, tmp.dir, now);
    try std.testing.expectEqualStrings("older", c.newestFfmpeg().?);
}
