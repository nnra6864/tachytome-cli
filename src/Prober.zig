//! Keeps this machine's capabilities up to date. The probe runs on its own thread so the main loop never waits
//! for ffmpeg, and one probe runs at a time. `poll` starts one when the ffmpeg program changes or is replaced
//! and hands the result to the hub when it is done.
//!
//! The thread keeps a pointer to the prober, so it must not move once a probe started.

const std = @import("std");
const builtin = @import("builtin");
const Capabilities = @import("Capabilities.zig");
const constants = @import("constants.zig");
const Hub = @import("Hub.zig");
const log = @import("log.zig");
const probe = @import("probe.zig");
const test_util = @import("test_util.zig");

const Prober = @This();
const Allocator = std.mem.Allocator;
const Io = std.Io;

const windows_exe_ext = ".exe";

/// Where a program was found and when it was last changed.
pub const Location = struct {
    path: []u8,
    mtime_ns: i96,

    fn eql(a: ?Location, b: ?Location) bool {
        const x = a orelse return b == null;
        const y = b orelse return false;
        return x.mtime_ns == y.mtime_ns and std.mem.eql(u8, x.path, y.path);
    }
};

/// Which program a prober watches: the one `local` renders with, or the `ffmpeg` in `PATH` that hosts get.
pub const Subject = enum { local, default };

gpa: Allocator,
subject: Subject = .local,
path_env: ?[]const u8,
program: ?[]u8 = null,
location: ?Location = null,
last_check_ms: i64 = 0,
thread: ?std.Thread = null,
job_program: []u8 = &.{},
result: Capabilities = .{},
done: std.atomic.Value(bool) = .init(false),
stop: std.atomic.Value(bool) = .init(false),

/// `path_env` is the `PATH` of the daemon, where a program without a folder is looked for.
pub fn init(gpa: Allocator, path_env: ?[]const u8) Prober {
    return .{ .gpa = gpa, .path_env = path_env };
}

/// Ends a running probe, which can take as long as the hardware test it is in, and frees everything.
pub fn deinit(p: *Prober) void {
    p.stop.store(true, .monotonic);
    if (p.thread) |thread| {
        thread.join();
        p.gpa.free(p.job_program);
    }
    p.result.deinit(p.gpa);
    if (p.program) |program| p.gpa.free(program);
    if (p.location) |location| p.gpa.free(location.path);
    p.* = undefined;
}

/// Call every tick. Stores a finished probe in `hub.devices` and starts a new one when the program of the
/// newest hello (`ffmpeg` without one, or for the `default` subject) is a different file than the last probed, or changed on disk.
/// The file is looked at on a new program and then at most every `constants.ffmpeg_recheck_ms`.
pub fn poll(p: *Prober, io: Io, now_ms: i64, hub: *Hub) void {
    if (p.thread != null) {
        if (!p.done.load(.acquire)) return;
        p.finish(hub);
    }
    const wanted = switch (p.subject) {
        .local => hub.localProgram(),
        .default => constants.default_ffmpeg,
    };
    const changed = p.check(io, now_ms, wanted) catch |e| {
        log.warn("cannot check ffmpeg {s}: {t}", .{ wanted, e });
        return;
    };
    if (changed) p.start(io, wanted);
}

fn finish(p: *Prober, hub: *Hub) void {
    p.thread.?.join();
    p.thread = null;
    const is_default = std.mem.eql(u8, p.job_program, constants.default_ffmpeg);
    p.gpa.free(p.job_program);
    p.job_program = &.{};
    const caps = p.result;
    p.result = .{};
    const changed = switch (p.subject) {
        .local => hub.devices.setLocal(p.gpa, caps),
        .default => hub.devices.setDefaultCaps(p.gpa, caps),
    };
    if (p.subject == .local and hub.devices.local_is_default != is_default) {
        hub.devices.local_is_default = is_default;
        hub.devices_dirty = true;
    }
    if (changed) hub.devices_dirty = true;
}

fn start(p: *Prober, io: Io, program: []const u8) void {
    p.job_program = p.gpa.dupe(u8, program) catch |e| {
        log.warn("cannot probe ffmpeg {s}: {t}", .{ program, e });
        return;
    };
    p.done.store(false, .monotonic);
    p.thread = std.Thread.spawn(.{}, work, .{ p, io }) catch |e| {
        log.warn("cannot probe ffmpeg {s}: {t}", .{ program, e });
        p.gpa.free(p.job_program);
        p.job_program = &.{};
        return;
    };
}

fn work(p: *Prober, io: Io) void {
    p.result = probe.run(p.gpa, io, p.job_program, &p.stop);
    p.done.store(true, .release);
}

/// True when `wanted` has to be probed: it was never probed, or it is another file or was changed since.
/// Remembers `wanted` and where it is.
fn check(p: *Prober, io: Io, now_ms: i64, wanted: []const u8) !bool {
    const same_name = if (p.program) |program| std.mem.eql(u8, program, wanted) else false;
    if (same_name and now_ms - p.last_check_ms < constants.ffmpeg_recheck_ms) return false;
    p.last_check_ms = now_ms;
    const found = try locate(p.gpa, io, p.path_env, wanted);
    errdefer if (found) |location| p.gpa.free(location.path);
    const name = if (same_name) null else try p.gpa.dupe(u8, wanted);
    const first = p.program == null;
    const changed = first or !Location.eql(p.location, found);
    if (name) |copy| {
        if (p.program) |old| p.gpa.free(old);
        p.program = copy;
    }
    if (p.location) |old| p.gpa.free(old.path);
    p.location = found;
    return changed;
}

/// Finds `program` the way a shell does: a name with a folder is that file, a bare name is looked up in the
/// folders of `path_env`. Null when there is no such file.
pub fn locate(gpa: Allocator, io: Io, path_env: ?[]const u8, program: []const u8) Allocator.Error!?Location {
    if (std.mem.findAny(u8, program, "/\\") != null) return stat(gpa, io, program);
    var dirs = std.mem.tokenizeScalar(u8, path_env orelse return null, Io.Dir.path.delimiter);
    while (dirs.next()) |dir| {
        const candidate = try Io.Dir.path.join(gpa, &.{ dir, program });
        defer gpa.free(candidate);
        if (try stat(gpa, io, candidate)) |found| return found;
    }
    return null;
}

fn stat(gpa: Allocator, io: Io, path: []const u8) Allocator.Error!?Location {
    if (try statFile(gpa, io, path)) |found| return found;
    if (builtin.os.tag != .windows) return null;
    const with_ext = try std.mem.concat(gpa, u8, &.{ path, windows_exe_ext });
    defer gpa.free(with_ext);
    return statFile(gpa, io, with_ext);
}

fn statFile(gpa: Allocator, io: Io, path: []const u8) Allocator.Error!?Location {
    const info = Io.Dir.cwd().statFile(io, path, .{}) catch return null;
    if (info.kind != .file) return null;
    return .{ .path = try gpa.dupe(u8, path), .mtime_ns = info.mtime.toNanoseconds() };
}

fn waitForProbe(p: *Prober, io: Io, hub: *Hub) !void {
    var waited_ms: i64 = 0;
    while (p.thread != null) : (waited_ms += 10) {
        if (waited_ms > 20_000) return error.ProbeTookTooLong;
        try io.sleep(.fromMilliseconds(10), .awake);
        p.poll(io, 0, hub);
    }
}

fn contains(list: []const []const u8, name: []const u8) bool {
    for (list) |entry| {
        if (std.mem.eql(u8, entry, name)) return true;
    }
    return false;
}

test "a program with a folder is that file, a bare name is found in PATH" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "ffmpeg", .data = "x" });
    try tmp.dir.createDir(io, "folder", .default_dir);
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);
    const full = try std.fmt.allocPrint(gpa, "{s}{c}ffmpeg", .{ dir, Io.Dir.path.sep });
    defer gpa.free(full);
    const path_env = try std.fmt.allocPrint(gpa, "/nonexistent{c}{s}{c}/usr", .{ Io.Dir.path.delimiter, dir, Io.Dir.path.delimiter });
    defer gpa.free(path_env);

    const direct = (try locate(gpa, io, null, full)).?;
    defer gpa.free(direct.path);
    try std.testing.expectEqualStrings(full, direct.path);
    const bare = (try locate(gpa, io, path_env, "ffmpeg")).?;
    defer gpa.free(bare.path);
    try std.testing.expectEqualStrings(full, bare.path);
    try std.testing.expectEqual(direct.mtime_ns, bare.mtime_ns);
    try std.testing.expect(try locate(gpa, io, path_env, "nope") == null);
    try std.testing.expect(try locate(gpa, io, null, "ffmpeg") == null);
    try std.testing.expect(try locate(gpa, io, path_env, "") == null);
    try std.testing.expect(try locate(gpa, io, null, "/nonexistent/ffmpeg") == null);
    try std.testing.expect(try locate(gpa, io, null, dir) == null);
}

test "a program is probed once, again when it is another file or its mtime changes, never more than every 30 seconds" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b", .data = "x" });
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);
    const a = try std.fmt.allocPrint(gpa, "{s}{c}a", .{ dir, Io.Dir.path.sep });
    defer gpa.free(a);
    const b = try std.fmt.allocPrint(gpa, "{s}{c}b", .{ dir, Io.Dir.path.sep });
    defer gpa.free(b);
    const thirty = constants.ffmpeg_recheck_ms;

    var p = Prober.init(gpa, dir);
    defer p.deinit();
    try std.testing.expect(try p.check(io, 1000, a));
    try std.testing.expect(!try p.check(io, 1000, a));
    try tmp.dir.setTimestamps(io, "a", .{ .modify_timestamp = .{ .new = .fromNanoseconds(5 * std.time.ns_per_s) } });
    try std.testing.expect(!try p.check(io, 1000 + thirty - 1, a));
    try std.testing.expect(try p.check(io, 1000 + thirty, a));
    try std.testing.expect(!try p.check(io, 1000 + 2 * thirty, a));
    try std.testing.expect(try p.check(io, 1000 + 2 * thirty + 1, b));
    try std.testing.expect(try p.check(io, 1000 + 2 * thirty + 2, a));
}

test "the same file under another name is not probed again, a missing program is probed once" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "ffmpeg", .data = "x" });
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);
    const full = try std.fmt.allocPrint(gpa, "{s}{c}ffmpeg", .{ dir, Io.Dir.path.sep });
    defer gpa.free(full);

    var p = Prober.init(gpa, dir);
    defer p.deinit();
    try std.testing.expect(try p.check(io, 0, "ffmpeg"));
    try std.testing.expect(!try p.check(io, 1, full));
    try std.testing.expect(try p.check(io, 2, "nowhere"));
    try std.testing.expect(!try p.check(io, 3, "nowhere"));
    try std.testing.expect(!try p.check(io, 3 + constants.ffmpeg_recheck_ms, "nowhere"));
    try tmp.dir.writeFile(io, .{ .sub_path = "nowhere", .data = "x" });
    try std.testing.expect(try p.check(io, 4 + 2 * constants.ffmpeg_recheck_ms, "nowhere"));
}

test "poll probes the program of the newest hello and puts the result in the devices" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const script = try test_util.fakeFfmpeg(gpa, io, tmp.dir);
    defer gpa.free(script);
    var hub = Hub.init(gpa, false);
    defer hub.deinit();
    try hub.clients.hello(gpa, 1, "/nonexistent/ffmpeg");
    try hub.clients.hello(gpa, 2, script);

    var p = Prober.init(gpa, null);
    defer p.deinit();
    p.poll(io, 0, &hub);
    try std.testing.expect(p.thread != null);
    try p.waitForProbe(io, &hub);
    try std.testing.expect(hub.devices_dirty);
    const caps = hub.devices.local;
    try std.testing.expectEqualStrings("7.1.1", caps.ffmpeg.?);
    try std.testing.expect(contains(caps.encoders, "libx264"));
    try std.testing.expect(contains(caps.encoders, "aac"));
    try std.testing.expect(contains(caps.encoders, "h264_nvenc"));
    try std.testing.expect(!contains(caps.encoders, "hevc_nvenc"));
    try std.testing.expect(!contains(caps.encoders, "h264_vaapi"));
    try std.testing.expect(!contains(caps.encoders, "h264_qsv"));
    try std.testing.expectEqual(@as(usize, 2), caps.features.len);
    try std.testing.expectEqualStrings("setts", caps.features[0]);
    try std.testing.expectEqualStrings("drop", caps.features[1]);
    p.poll(io, 1, &hub);
    try std.testing.expect(p.thread == null);
}

test "a program that is not there gives empty capabilities and is not probed in a loop" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var hub = Hub.init(gpa, false);
    defer hub.deinit();
    try hub.clients.hello(gpa, 1, "/nonexistent/folder/ffmpeg");
    var p = Prober.init(gpa, null);
    defer p.deinit();
    p.poll(io, 0, &hub);
    try std.testing.expect(p.thread != null);
    try p.waitForProbe(io, &hub);
    try std.testing.expectEqual(@as(?[]const u8, null), hub.devices.local.ffmpeg);
    try std.testing.expectEqual(@as(usize, 0), hub.devices.local.encoders.len);
    try std.testing.expect(!hub.devices.local_is_default);
    p.poll(io, 1000, &hub);
    p.poll(io, 2000, &hub);
    try std.testing.expect(p.thread == null);
}

test "a program that is not ffmpeg gives empty capabilities" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "tool", .data = "#!/bin/sh\necho hello\n", .flags = .{ .permissions = .executable_file } });
    const path = try tmp.dir.realPathFileAlloc(io, "tool", gpa);
    defer gpa.free(path);
    var hub = Hub.init(gpa, false);
    defer hub.deinit();
    try hub.clients.hello(gpa, 1, path);
    var p = Prober.init(gpa, null);
    defer p.deinit();
    p.poll(io, 0, &hub);
    try p.waitForProbe(io, &hub);
    try std.testing.expectEqual(@as(?[]const u8, null), hub.devices.local.ffmpeg);
}

test "a replaced ffmpeg is probed again and the devices change" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const script = try test_util.fakeFfmpeg(gpa, io, tmp.dir);
    defer gpa.free(script);
    var hub = Hub.init(gpa, false);
    defer hub.deinit();
    try hub.clients.hello(gpa, 1, script);
    var p = Prober.init(gpa, null);
    defer p.deinit();
    p.poll(io, 0, &hub);
    try p.waitForProbe(io, &hub);
    try std.testing.expectEqualStrings("7.1.1", hub.devices.local.ffmpeg.?);
    hub.devices_dirty = false;
    try tmp.dir.writeFile(io, .{ .sub_path = "version.txt", .data = "ffmpeg version n8.0.1 Copyright\n" });
    try tmp.dir.setTimestamps(io, "ffmpeg", .{ .modify_timestamp = .{ .new = .fromNanoseconds(5 * std.time.ns_per_s) } });
    p.poll(io, constants.ffmpeg_recheck_ms - 1, &hub);
    try std.testing.expect(p.thread == null);
    p.poll(io, constants.ffmpeg_recheck_ms, &hub);
    try std.testing.expect(p.thread != null);
    try p.waitForProbe(io, &hub);
    try std.testing.expectEqualStrings("n8.0.1", hub.devices.local.ffmpeg.?);
    try std.testing.expect(hub.devices_dirty);
}

test "hosts get the ffmpeg in PATH while local renders with another one" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const script = try test_util.fakeFfmpeg(gpa, io, tmp.dir);
    defer gpa.free(script);
    var hub = Hub.init(gpa, false);
    defer hub.deinit();
    try hub.clients.hello(gpa, 1, "/nonexistent/ffmpeg");
    var local = Prober.init(gpa, null);
    defer local.deinit();
    local.poll(io, 0, &hub);
    try local.waitForProbe(io, &hub);
    // The fake answers under its full path, what matters is where the result goes.
    var other = Prober.init(gpa, null);
    defer other.deinit();
    other.subject = .default;
    other.start(io, script);
    while (!other.done.load(.acquire)) try io.sleep(.fromMilliseconds(5), .awake);
    other.finish(&hub);
    try std.testing.expectEqual(null, hub.devices.local.ffmpeg);
    try std.testing.expectEqualStrings("7.1.1", hub.devices.offered().ffmpeg.?);
}
