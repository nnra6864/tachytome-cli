//! The `local` device: renders one job at a time from the queue with this machine's ffmpeg.
//! The queue says what should happen, `poll` makes the running ffmpeg follow it: a job that was cancelled or
//! replaced is killed, one marked paused is paused. Never waits for ffmpeg, except in `stop`.

const std = @import("std");
const command = @import("command.zig");
const constants = @import("constants.zig");
const Hub = @import("Hub.zig");
const Job = @import("Job.zig");
const job_file = @import("job_file.zig");
const log = @import("log.zig");
const recovery = @import("recovery.zig");
const Render = @import("Render.zig");

const Local = @This();
const Allocator = std.mem.Allocator;
const Io = std.Io;

const device = constants.local_device_name;
const spawn_log_max = 128;

gpa: Allocator,
render: ?*Render = null,
job_id: []u8 = &.{},
temp: []u8 = &.{},
// The job left the queue or was replaced, its ffmpeg was killed and only its temp output is left to delete.
abandoned: bool = false,
progress: [constants.progress_block_max_bytes]u8 = undefined,
progress_len: ?usize = null,

/// Nothing running.
pub fn init(gpa: Allocator) Local {
    return .{ .gpa = gpa };
}

/// Frees what is left, call `stop` first.
pub fn deinit(l: *Local) void {
    std.debug.assert(l.render == null);
    l.forget();
    l.* = undefined;
}

/// Call every tick, after the requests. Follows the queue, and writes progress and the end of a run to the
/// job's status file in `jobs_dir`.
pub fn poll(l: *Local, io: Io, hub: *Hub, jobs_dir: Io.Dir) void {
    if (l.render) |r| {
        l.follow(io, hub, jobs_dir, r);
        if (r.takeProgress(&l.progress)) |block| {
            l.progress_len = block.len;
            if (!l.abandoned) l.writeStatus(io, hub, jobs_dir);
        }
        if (r.isDone()) l.finish(io, hub, jobs_dir);
    }
}

/// Whether a job can start.
pub fn isFree(l: *const Local) bool {
    return l.render == null;
}

/// Whether the job `id` still has an ffmpeg here.
pub fn has(l: *const Local, id: []const u8) bool {
    return l.render != null and std.mem.eql(u8, l.job_id, id);
}

/// Ends a running job for a clean stop: kills its ffmpeg, waits for it, deletes its temp output and puts it
/// back at the front, waiting, so the next start runs it again. One that just finished is kept `done`.
pub fn stop(l: *Local, io: Io, hub: *Hub, jobs_dir: Io.Dir) void {
    const r = l.render orelse return;
    _ = r.act(.kill) catch |e| log.warn("cannot kill ffmpeg {d}: {t}", .{ r.pid, e });
    r.wait();
    const index = if (l.abandoned) null else hub.queue.find(l.job_id);
    if (index != null and l.succeeded(io, r)) return l.finish(io, hub, jobs_dir);
    recovery.deleteFile(io, l.temp);
    if (index) |i| {
        log.info("job {s}: stopped, back to the front", .{l.job_id});
        _ = hub.queue.requeueFront(i);
        hub.queue_dirty = true;
    }
    l.release(hub);
}

fn follow(l: *Local, io: Io, hub: *Hub, jobs_dir: Io.Dir, r: *Render) void {
    if (l.abandoned) return;
    const index = hub.queue.find(l.job_id);
    const state: Job.State = if (index) |i| hub.queue.jobs.items[i].state else .waiting;
    switch (state) {
        .rendering, .paused => {
            const pause = state == .paused;
            if (pause == r.paused) return;
            const acted = r.act(if (pause) .pause else .@"resume") catch |e| {
                log.warn("job {s}: cannot {s} ffmpeg: {t}", .{ l.job_id, if (pause) "pause" else "resume", e });
                return;
            };
            if (!acted) return;
            log.info("job {s}: {s}", .{ l.job_id, if (pause) "paused" else "resumed" });
            l.writeStatus(io, hub, jobs_dir);
        },
        else => {
            log.info("job {s}: {s}, killing its ffmpeg", .{ l.job_id, if (index == null) "cancelled" else "replaced" });
            _ = r.act(.kill) catch |e| log.warn("cannot kill ffmpeg {d}: {t}", .{ r.pid, e });
            l.abandoned = true;
            hub.devices_dirty = true;
        },
    }
}

fn finish(l: *Local, io: Io, hub: *Hub, jobs_dir: Io.Dir) void {
    const r = l.render.?;
    r.wait();
    // The last block can arrive between the take in `poll` and the end of the thread.
    if (r.takeProgress(&l.progress)) |block| l.progress_len = block.len;
    const index = if (l.abandoned) null else hub.queue.find(l.job_id);
    if (index) |i| {
        const job = &hub.queue.jobs.items[i];
        job.running_on = null;
        job.pid = null;
        if (l.succeeded(io, r)) {
            log.info("job {s}: done", .{l.job_id});
            job.state = .done;
            l.writeStatusOf(io, hub, jobs_dir, .{ .state = .done, .device = device, .progress = l.lastProgress() });
        } else {
            recovery.deleteFile(io, l.temp);
            l.fail(job, r);
            l.writeStatusOf(io, hub, jobs_dir, .{
                .state = .failed,
                .device = device,
                .progress = l.lastProgress(),
                .error_text = constants.ffmpeg_error,
                .log = r.tail.text(),
            });
        }
        hub.queue_dirty = true;
    } else {
        recovery.deleteFile(io, l.temp);
    }
    l.release(hub);
}

fn fail(l: *Local, job: *Job, r: *const Render) void {
    switch (r.outcome) {
        .term => |term| log.warn("job {s}: failed, ffmpeg {f}", .{ l.job_id, term }),
        .lost => |e| log.warn("job {s}: failed, cannot wait for ffmpeg: {t}", .{ l.job_id, e }),
    }
    job.state = .failed;
    job.setError(l.gpa, constants.ffmpeg_error) catch |e| log.err("job {s}: {t}", .{ l.job_id, e });
}

fn succeeded(l: *const Local, io: Io, r: *const Render) bool {
    const ok = switch (r.outcome) {
        .term => |term| term.success(),
        .lost => false,
    };
    if (!ok) return false;
    _ = Io.Dir.cwd().statFile(io, l.temp, .{}) catch {
        log.warn("job {s}: ffmpeg ended well but {s} is not there", .{ l.job_id, l.temp });
        return false;
    };
    return true;
}

fn release(l: *Local, hub: *Hub) void {
    l.render.?.destroy();
    l.render = null;
    l.forget();
    l.leave(hub);
    hub.devices_dirty = true;
}

fn forget(l: *Local) void {
    l.gpa.free(l.job_id);
    l.gpa.free(l.temp);
    l.job_id = &.{};
    l.temp = &.{};
    l.abandoned = false;
    l.progress_len = null;
}

/// Starts the waiting job at `index`, `local` must be free. Does nothing when a host's job came first.
pub fn start(l: *Local, io: Io, hub: *Hub, jobs_dir: Io.Dir, index: usize) void {
    if (hub.guests) |guests| if (!guests.claimLocal()) return;
    l.begin(io, hub, jobs_dir, &hub.queue.jobs.items[index]);
    if (l.render == null) l.leave(hub);
}

fn leave(_: *Local, hub: *Hub) void {
    if (hub.guests) |guests| guests.releaseLocal();
}

fn begin(l: *Local, io: Io, hub: *Hub, jobs_dir: Io.Dir, job: *Job) void {
    hub.queue_dirty = true;
    var arena: std.heap.ArenaAllocator = .init(l.gpa);
    defer arena.deinit();
    const argv = command.build(arena.allocator(), job) catch |e| return l.failStart(io, hub, jobs_dir, job, e);
    const id = l.gpa.dupe(u8, job.id) catch |e| return l.failStart(io, hub, jobs_dir, job, e);
    const temp = l.gpa.dupe(u8, job.temp) catch |e| {
        l.gpa.free(id);
        return l.failStart(io, hub, jobs_dir, job, e);
    };
    // What a host's job writes besides its output stays in its folder.
    const cwd = if (job.isGuest()) Io.Dir.path.dirname(job.temp) else null;
    const r = Render.start(l.gpa, io, argv, cwd) catch |e| {
        l.gpa.free(id);
        l.gpa.free(temp);
        return l.failStart(io, hub, jobs_dir, job, e);
    };
    l.render = r;
    l.job_id = id;
    l.temp = temp;
    job.state = .rendering;
    job.running_on = device;
    job.pid = r.pid;
    hub.devices_dirty = true;
    log.info("job {s}: rendering, ffmpeg {d}", .{ job.id, r.pid });
    l.writeStatus(io, hub, jobs_dir);
}

fn failStart(l: *Local, io: Io, hub: *Hub, jobs_dir: Io.Dir, job: *Job, e: anyerror) void {
    log.warn("job {s}: cannot start {s}: {t}", .{ job.id, if (job.args.len > 0) job.args[0] else "nothing", e });
    job.state = .failed;
    job.setError(l.gpa, constants.spawn_error) catch |oom| log.err("job {s}: {t}", .{ job.id, oom });
    var buf: [spawn_log_max]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "cannot start ffmpeg: {t}", .{e}) catch "cannot start ffmpeg";
    hub.report(io, jobs_dir, job.id, .{ .state = .failed, .device = device, .error_text = constants.spawn_error, .log = text });
}

fn lastProgress(l: *const Local) ?[]const u8 {
    return if (l.progress_len) |len| l.progress[0..len] else null;
}

fn writeStatus(l: *Local, io: Io, hub: *Hub, jobs_dir: Io.Dir) void {
    const index = hub.queue.find(l.job_id) orelse return;
    const state = hub.queue.jobs.items[index].state;
    l.writeStatusOf(io, hub, jobs_dir, .{ .state = state, .device = device, .progress = l.lastProgress() });
}

fn writeStatusOf(l: *Local, io: Io, hub: *Hub, jobs_dir: Io.Dir, status: job_file.Status) void {
    hub.report(io, jobs_dir, l.job_id, status);
}

const Capabilities = @import("Capabilities.zig");
const dispatch = @import("dispatch.zig");
const Prober = @import("Prober.zig");
const Queue = @import("Queue.zig");
const daemon = @import("daemon.zig");
const os_process = @import("os_process.zig");
const test_util = @import("test_util.zig");

const test_wait_ms: i64 = 30_000;
const test_step_ms: i64 = 50;

/// A hub, a `local` and a folder, with the real ffmpeg from `PATH`.
const Rig = struct {
    gpa: Allocator,
    io: Io,
    tmp: std.testing.TmpDir,
    dir: [:0]u8,
    ffmpeg: []u8,
    hub: Hub,
    local: Local,

    fn init(r: *Rig) !void {
        const gpa = std.testing.allocator;
        const io = std.testing.io;
        const path_env = std.testing.environ.getAlloc(gpa, "PATH") catch return error.SkipZigTest;
        defer gpa.free(path_env);
        const found = try Prober.locate(gpa, io, path_env, "ffmpeg") orelse return error.SkipZigTest;
        r.* = .{ .gpa = gpa, .io = io, .tmp = std.testing.tmpDir(.{ .iterate = true }), .dir = undefined, .ffmpeg = found.path, .hub = Hub.init(gpa, false), .local = Local.init(gpa) };
        r.dir = try r.tmp.dir.realPathFileAlloc(io, ".", gpa);
        const caps = try Capabilities.build(gpa, .{ .version = "ffmpeg version n9.1\n", .encoders = "", .bsfs = "" }, test_util.AllowHardware{});
        _ = r.hub.devices.setLocal(gpa, caps);
    }

    fn deinit(r: *Rig) void {
        r.local.stop(r.io, &r.hub, r.tmp.dir);
        r.local.deinit();
        r.hub.deinit();
        r.gpa.free(r.dir);
        r.gpa.free(r.ffmpeg);
        r.tmp.cleanup();
    }

    fn path(r: *Rig, buf: []u8, name: []const u8) []const u8 {
        return std.fmt.bufPrint(buf, "{s}{c}{s}", .{ r.dir, Io.Dir.path.sep, name }) catch unreachable; // tests use short names
    }

    /// Queues job `id` writing `<id>.mkv`, `args` without the program, which is the real ffmpeg.
    fn submit(r: *Rig, id: []const u8, args: []const []const u8, input: []const u8) !void {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(r.gpa);
        try argv.append(r.gpa, r.ffmpeg);
        try argv.appendSlice(r.gpa, args);
        var name_buf: [64]u8 = undefined;
        var temp_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "{s}.mkv", .{id});
        const job: Job = .{
            .id = id,
            .owner = 1,
            .args = argv.items,
            .input = .{ .path = input },
            .temp = r.path(&temp_buf, name),
            .needs = null,
            .device = null,
            .settings = null,
        };
        try std.testing.expect(try r.hub.queue.submit(r.gpa, &job, null));
    }

    fn tick(r: *Rig) !void {
        r.local.poll(r.io, &r.hub, r.tmp.dir);
        dispatch.run(r.io, &r.hub, &r.local, null, r.tmp.dir, 0);
        try r.io.sleep(.fromMilliseconds(test_step_ms), .awake);
    }

    fn ticks(r: *Rig, ms: i64) !void {
        var waited: i64 = 0;
        while (waited < ms) : (waited += test_step_ms) try r.tick();
    }

    fn untilState(r: *Rig, id: []const u8, state: Job.State) !void {
        var waited: i64 = 0;
        while (waited < test_wait_ms) : (waited += test_step_ms) {
            if (r.stateOf(id) == state and (state != .done or r.local.render == null)) return;
            try r.tick();
        }
        return error.TestTimeout;
    }

    fn untilProgress(r: *Rig, id: []const u8) !void {
        var waited: i64 = 0;
        while (waited < test_wait_ms) : (waited += test_step_ms) {
            const text = try r.status(id);
            defer r.gpa.free(text);
            if (std.mem.indexOf(u8, text, "\"progress\":\"") != null) return;
            try r.tick();
        }
        return error.TestTimeout;
    }

    fn untilIdle(r: *Rig) !void {
        var waited: i64 = 0;
        while (waited < test_wait_ms) : (waited += test_step_ms) {
            if (r.local.render == null) return;
            try r.tick();
        }
        return error.TestTimeout;
    }

    fn stateOf(r: *Rig, id: []const u8) ?Job.State {
        const index = r.hub.queue.find(id) orelse return null;
        return r.hub.queue.jobs.items[index].state;
    }

    fn status(r: *Rig, id: []const u8) ![]u8 {
        var buf: [64]u8 = undefined;
        const name = job_file.fileName(&buf, id).?;
        return r.tmp.dir.readFileAlloc(r.io, name, r.gpa, .limited(1 << 20)) catch |e| switch (e) {
            error.FileNotFound => r.gpa.dupe(u8, ""),
            else => e,
        };
    }

    fn exists(r: *Rig, name: []const u8) bool {
        _ = r.tmp.dir.statFile(r.io, name, .{}) catch return false;
        return true;
    }
};

const slow_clip = [_][]const u8{ "-y", "-hide_banner", "-re", "-f", "lavfi", "-i", "testsrc=d=3:s=160x120:r=25", "-c:v", "mpeg4", "-f", "matroska", "{output}" };
const long_clip = [_][]const u8{ "-y", "-hide_banner", "-re", "-f", "lavfi", "-i", "testsrc=d=30:s=160x120:r=25", "-c:v", "mpeg4", "-f", "matroska", "{output}" };

test "real ffmpeg renders a clip with progress, pauses, resumes and ends done" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.submit("a", &slow_clip, "");
    try r.tick();
    try std.testing.expectEqual(Job.State.rendering, r.stateOf("a").?);
    try std.testing.expectEqualStrings(device, r.hub.queue.jobs.items[0].running_on.?);
    try std.testing.expect(r.hub.queue.jobs.items[0].pid != null);
    try std.testing.expect(r.hub.isRendering());
    try r.untilProgress("a");

    try std.testing.expect(r.hub.queue.pauseJob("a"));
    try r.ticks(600);
    const paused = try r.status("a");
    defer r.gpa.free(paused);
    try std.testing.expect(std.mem.startsWith(u8, paused, "{\"state\":\"paused\""));
    try r.ticks(1200);
    const still = try r.status("a");
    defer r.gpa.free(still);
    try std.testing.expectEqualStrings(paused, still);

    try std.testing.expect(r.hub.queue.resumeJob("a"));
    try r.untilState("a", .done);
    const done = try r.status("a");
    defer r.gpa.free(done);
    try std.testing.expect(std.mem.startsWith(u8, done, "{\"state\":\"done\""));
    try std.testing.expect(std.mem.indexOf(u8, done, "progress=end") != null);
    try std.testing.expect(r.exists("a.mkv"));
    try std.testing.expectEqual(@as(?u32, null), r.hub.queue.jobs.items[0].pid);
    try std.testing.expect(!r.hub.isRendering());
}

test "real ffmpeg reads the input file of a job" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    var in_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const input = r.path(&in_buf, "in.mkv");
    const made = try std.process.run(r.gpa, r.io, .{ .argv = &.{ r.ffmpeg, "-y", "-hide_banner", "-f", "lavfi", "-i", "testsrc=d=1:s=160x120:r=25", "-c:v", "mpeg4", input } });
    r.gpa.free(made.stdout);
    r.gpa.free(made.stderr);
    try std.testing.expect(made.term.success());
    try r.submit("b", &.{ "-y", "-hide_banner", "-i", "{input}", "-c", "copy", "-f", "matroska", "{output}" }, input);
    try r.untilState("b", .done);
    try std.testing.expect(r.exists("b.mkv"));
}

test "a failing ffmpeg fails the job with the tail of its stderr, a missing program fails to spawn" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.submit("bad", &.{ "-hide_banner", "-i", "{input}", "{output}" }, "/nonexistent/in.mkv");
    try r.untilState("bad", .failed);
    try r.untilIdle();
    const failed = try r.status("bad");
    defer r.gpa.free(failed);
    try std.testing.expect(std.mem.indexOf(u8, failed, "\"error\":\"ffmpeg\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, failed, "nonexistent") != null);
    try std.testing.expectEqualStrings(constants.ffmpeg_error, r.hub.queue.jobs.items[0].error_text.?);

    const job: Job = .{ .id = "gone", .owner = 1, .args = &.{"/nonexistent/ffmpeg"}, .input = .{ .path = "p" }, .temp = "t", .needs = null, .device = null, .settings = null };
    _ = try r.hub.queue.submit(r.gpa, &job, null);
    try r.tick();
    try std.testing.expectEqual(Job.State.failed, r.stateOf("gone").?);
    try std.testing.expectEqualStrings(constants.spawn_error, r.hub.queue.jobs.items[1].error_text.?);
}

test "a render that fails half way leaves no temp output" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.submit("half", &long_clip, "");
    try r.untilProgress("half");
    try std.testing.expect(r.exists("half.mkv"));
    os_process.killOrphan(r.io, r.hub.queue.jobs.items[0].pid.?, r.ffmpeg);
    try r.untilState("half", .failed);
    try r.untilIdle();
    try std.testing.expect(!r.exists("half.mkv"));
}

test "cancel kills a running ffmpeg and deletes its temp, replace restarts it" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.submit("c", &long_clip, "");
    try r.untilProgress("c");
    try std.testing.expect(r.exists("c.mkv"));
    try std.testing.expect(r.hub.queue.cancel(r.gpa, "c"));
    try r.untilIdle();
    try std.testing.expect(!r.exists("c.mkv"));
    try std.testing.expect(r.hub.queue.isEmpty());

    try r.submit("d", &long_clip, "");
    try r.untilProgress("d");
    const first_pid = r.hub.queue.jobs.items[0].pid.?;
    var edited = try r.hub.queue.jobs.items[0].clone(r.gpa);
    defer edited.deinit(r.gpa);
    var temp_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    edited.temp = r.path(&temp_buf, "d2.mkv");
    try std.testing.expect(try r.hub.queue.replace(r.gpa, &edited));
    try r.untilState("d", .rendering);
    try std.testing.expect(!r.exists("d.mkv"));
    try std.testing.expect(r.hub.queue.jobs.items[0].pid.? != first_pid);
}

test "a clean stop kills ffmpeg, deletes temp and leaves the job waiting at the front" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.submit("e", &long_clip, "");
    try r.submit("f", &long_clip, "");
    try r.untilProgress("e");
    try std.testing.expect(r.hub.queue.move("f", 0));
    try std.testing.expectEqualStrings("e", r.hub.queue.jobs.items[1].id);
    r.hub.queue_dirty = false;
    r.local.stop(r.io, &r.hub, r.tmp.dir);
    try std.testing.expect(r.local.render == null);
    try std.testing.expect(r.hub.queue_dirty);
    try std.testing.expect(!r.exists("e.mkv"));
    try std.testing.expectEqualStrings("e", r.hub.queue.jobs.items[0].id);
    try std.testing.expectEqual(Job.State.waiting, r.hub.queue.jobs.items[0].state);
    try std.testing.expectEqual(@as(?u32, null), r.hub.queue.jobs.items[0].pid);
}

test "a start after a killed daemon kills its leftover ffmpeg and puts the job first, waiting" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    var temp_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const temp = r.path(&temp_buf, "o.mkv");
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(r.gpa);
    try argv.append(r.gpa, r.ffmpeg);
    for (long_clip) |arg| try argv.append(r.gpa, if (std.mem.eql(u8, arg, "{output}")) temp else arg);
    var orphan = try std.process.spawn(r.io, .{ .argv = argv.items, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    defer orphan.kill(r.io);
    const pid = os_process.pidOf(&orphan);
    var waited: i64 = 0;
    while (!r.exists("o.mkv") and waited < test_wait_ms) : (waited += test_step_ms) try r.io.sleep(.fromMilliseconds(test_step_ms), .awake);
    try std.testing.expect(os_process.isRunning(r.io, pid, r.ffmpeg));

    var aw: std.Io.Writer.Allocating = .init(r.gpa);
    defer aw.deinit();
    var jw: std.json.Stringify = .{ .writer = &aw.writer };
    try jw.write(.{
        .version = 1,
        .jobs = .{
            .{ .id = "first", .owner = 1, .args = &[_][]const u8{"ffmpeg"}, .input = .{ .path = "p" }, .temp = "t", .state = "waiting" },
            .{ .id = "o", .owner = 1, .args = argv.items, .input = .{ .path = "p" }, .temp = temp, .state = "paused", .running_on = "local", .pid = pid },
        },
    });
    try r.tmp.dir.writeFile(r.io, .{ .sub_path = constants.queue_name, .data = aw.written() });
    try daemon.loadQueue(r.io, r.tmp.dir, &r.hub);

    try std.testing.expect(!os_process.isRunning(r.io, pid, r.ffmpeg));
    const term = try orphan.wait(r.io);
    try std.testing.expect(term == .signal);
    try std.testing.expect(!r.exists("o.mkv"));
    try std.testing.expect(r.hub.queue_dirty);
    try std.testing.expectEqualStrings("o", r.hub.queue.jobs.items[0].id);
    try std.testing.expectEqual(Job.State.waiting, r.hub.queue.jobs.items[0].state);
    try std.testing.expectEqual(@as(?u32, null), r.hub.queue.jobs.items[0].pid);
}
