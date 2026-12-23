//! What a start does with jobs the last daemon left rendering here: kills their ffmpeg if it still runs,
//! deletes their temp output and puts them back at the front, waiting.

const std = @import("std");
const constants = @import("constants.zig");
const Job = @import("Job.zig");
const log = @import("log.zig");
const os_process = @import("os_process.zig");
const Queue = @import("Queue.zig");
const test_util = @import("test_util.zig");

const Io = std.Io;

/// The real processes and files, what `recover` uses outside tests.
pub const System = struct {
    io: Io,

    pub fn isRunning(s: System, pid: u32, program: []const u8) bool {
        return os_process.isRunning(s.io, pid, program);
    }

    pub fn kill(s: System, pid: u32, program: []const u8) void {
        os_process.killOrphan(s.io, pid, program);
    }

    pub fn deleteTemp(s: System, path: []const u8) void {
        deleteFile(s.io, path);
    }
};

/// Deletes `path`, a missing file is fine and any other failure is logged.
pub fn deleteFile(io: Io, path: []const u8) void {
    Io.Dir.cwd().deleteFile(io, path) catch |e| switch (e) {
        error.FileNotFound => {},
        else => log.warn("cannot delete {s}: {t}", .{ path, e }),
    };
}

/// Recovers every job left `rendering` or `paused` on `local`, or `cutting`, in queue order, and keeps that order at the
/// front. Its ffmpeg is killed only when its pid runs the job's program. `system` needs `isRunning(pid, program)`,
/// `kill(pid, program)` and `deleteTemp(path)`. True when the queue changed.
pub fn recover(q: *Queue, system: anytype) bool {
    var moved: usize = 0;
    var i: usize = 0;
    while (i < q.jobs.items.len) : (i += 1) {
        const job = &q.jobs.items[i];
        if (!leftHere(job)) continue;
        if (job.pid) |pid| {
            if (job.args.len > 0 and system.isRunning(pid, job.args[0])) {
                log.info("job {s}: its ffmpeg {d} still runs, killing it", .{ job.id, pid });
                system.kill(pid, job.args[0]);
            }
        }
        system.deleteTemp(job.temp);
        if (job.cut) |cut| if (!cut.ready) system.deleteTemp(cut.path);
        log.info("job {s}: back to the front, it was {t} when the daemon stopped", .{ job.id, job.state });
        _ = q.requeueFront(i);
        if (moved != i) {
            const back = q.jobs.orderedRemove(0);
            q.jobs.insertAssumeCapacity(moved, back);
        }
        moved += 1;
    }
    return moved > 0;
}

fn leftHere(job: *const Job) bool {
    // The client may be gone too, and no device has any of it yet.
    if (job.state == .cutting) return true;
    if (job.state != .rendering and job.state != .paused) return false;
    const device = job.running_on orelse return false;
    return std.mem.eql(u8, device, constants.local_device_name);
}

const FakeSystem = struct {
    const max = 8;

    running: []const u32,
    killed: [max]u32 = undefined,
    killed_len: usize = 0,
    deleted: [max][]const u8 = undefined,
    deleted_len: usize = 0,
    first_program: []const u8 = "",

    pub fn isRunning(s: *FakeSystem, pid: u32, program: []const u8) bool {
        if (s.first_program.len == 0) s.first_program = program;
        return std.mem.indexOfScalar(u32, s.running, pid) != null;
    }

    pub fn kill(s: *FakeSystem, pid: u32, _: []const u8) void {
        s.killed[s.killed_len] = pid;
        s.killed_len += 1;
    }

    pub fn deleteTemp(s: *FakeSystem, path: []const u8) void {
        s.deleted[s.deleted_len] = path;
        s.deleted_len += 1;
    }
};

const left_queue =
    \\{"version":1,"jobs":[
    \\{"id":"w","owner":1,"args":["ffmpeg"],"input":{"path":"p"},"temp":"/t/w","state":"waiting"},
    \\{"id":"r","owner":1,"args":["/usr/bin/ffmpeg"],"input":{"path":"p"},"temp":"/t/r","state":"rendering","running_on":"local","pid":100},
    \\{"id":"d","owner":1,"args":["ffmpeg"],"input":{"path":"p"},"temp":"/t/d","state":"done"},
    \\{"id":"p","owner":1,"args":["ffmpeg"],"input":{"path":"p"},"temp":"/t/p","state":"paused","running_on":"local","pid":200},
    \\{"id":"phone","owner":1,"args":["ffmpeg"],"input":{"path":"p"},"temp":"/t/x","state":"rendering","running_on":"phone","pid":300}]}
;

test "jobs left rendering here go to the front in order, their live ffmpeg killed and temp deleted" {
    const gpa = std.testing.allocator;
    var q = try Queue.parse(gpa, left_queue);
    defer q.deinit(gpa);
    var system: FakeSystem = .{ .running = &.{ 100, 300 } };
    try std.testing.expect(recover(&q, &system));
    const order = [_][]const u8{ "r", "p", "w", "d", "phone" };
    for (order, q.jobs.items) |id, job| try std.testing.expectEqualStrings(id, job.id);
    try std.testing.expectEqual(Job.State.waiting, q.jobs.items[0].state);
    try std.testing.expectEqual(Job.State.waiting, q.jobs.items[1].state);
    try std.testing.expectEqual(@as(?u32, null), q.jobs.items[0].pid);
    try std.testing.expectEqual(@as(?[]const u8, null), q.jobs.items[1].running_on);
    try std.testing.expectEqual(Job.State.rendering, q.jobs.items[4].state);
    try std.testing.expectEqualSlices(u32, &.{100}, system.killed[0..system.killed_len]);
    try std.testing.expectEqual(@as(usize, 2), system.deleted_len);
    try std.testing.expectEqualStrings("/t/r", system.deleted[0]);
    try std.testing.expectEqualStrings("/t/p", system.deleted[1]);
    try std.testing.expectEqualStrings("/usr/bin/ffmpeg", system.first_program);
}

test "a pid that runs something else or no pid at all is never killed" {
    const gpa = std.testing.allocator;
    var q = try Queue.parse(gpa,
        \\{"version":1,"jobs":[
        \\{"id":"a","owner":1,"args":["ffmpeg"],"input":{"path":"p"},"temp":"/t/a","state":"rendering","running_on":"local"},
        \\{"id":"b","owner":1,"args":[],"input":{"path":"p"},"temp":"/t/b","state":"rendering","running_on":"local","pid":5}]}
    );
    defer q.deinit(gpa);
    var system: FakeSystem = .{ .running = &.{5} };
    try std.testing.expect(recover(&q, &system));
    try std.testing.expectEqual(@as(usize, 0), system.killed_len);
    try std.testing.expectEqual(@as(usize, 2), system.deleted_len);
}

test "a job left cutting goes back in line and its unfinished cut is deleted" {
    const gpa = std.testing.allocator;
    var q = try Queue.parse(gpa,
        \\{"version":1,"jobs":[
        \\{"id":"a","owner":1,"args":[],"input":{"path":"p"},"temp":"/t/a","can_cut":true,"cut":{"path":"/t/c","ready":false},"claimed":4,"state":"cutting","running_on":"phone"}]}
    );
    defer q.deinit(gpa);
    var system: FakeSystem = .{ .running = &.{} };
    try std.testing.expect(recover(&q, &system));
    try std.testing.expectEqual(Job.State.waiting, q.jobs.items[0].state);
    try std.testing.expect(q.jobs.items[0].needsCut() and q.jobs.items[0].claimed == null);
    try std.testing.expectEqualStrings("/t/c", system.deleted[1]);
}

test "a queue with nothing left rendering is not changed" {
    const gpa = std.testing.allocator;
    var buf: [256]u8 = undefined;
    var q: Queue = .{};
    defer q.deinit(gpa);
    var job = try test_util.job(gpa, test_util.jobText(&buf, "a"));
    defer job.deinit(gpa);
    _ = try q.submit(gpa, &job, null);
    var system: FakeSystem = .{ .running = &.{} };
    try std.testing.expect(!recover(&q, &system));
    try std.testing.expectEqual(@as(usize, 0), system.deleted_len);
}
