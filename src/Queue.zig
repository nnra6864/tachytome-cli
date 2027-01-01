//! Every job in order, and what a request does to it. The methods only change memory, the caller saves.
//! Each returns whether it changed something, a bad id is logged and changes nothing.
//! On a farm the jobs of hosts come after all others, so the indices clients know stay right.

const std = @import("std");
const constants = @import("constants.zig");
const fields = @import("fields.zig");
const Job = @import("Job.zig");
const log = @import("log.zig");
const test_util = @import("test_util.zig");

const Queue = @This();
const Allocator = std.mem.Allocator;
const Stringify = std.json.Stringify;
const Value = std.json.Value;

/// The error `Job.setError` and `Job.clone` give.
pub const Error = Allocator.Error;

/// Why `parse` could not use a file.
pub const ParseError = fields.Error || error{ InvalidJson, UnsupportedVersion };

/// Error text of a job that was queued with headers and lost them in a restart.
pub const headers_error = "headers";

jobs: std.ArrayList(Job) = .empty,
paused: bool = false,
/// Set by `parse` when it left jobs out, the next save would lose them.
incomplete: bool = false,

/// Frees every job.
pub fn deinit(q: *Queue, gpa: Allocator) void {
    for (q.jobs.items) |*job| job.deinit(gpa);
    q.jobs.deinit(gpa);
    q.* = undefined;
}

/// Index of the job with `id`.
pub fn find(q: *const Queue, id: []const u8) ?usize {
    for (q.jobs.items, 0..) |job, i| {
        if (std.mem.eql(u8, job.id, id)) return i;
    }
    return null;
}

/// How many jobs are this machine's own, the others follow them.
fn ownCount(q: *const Queue) usize {
    for (q.jobs.items, 0..) |*job, i| if (job.isGuest()) return i;
    return q.jobs.items.len;
}

/// Adds a copy of `job` at index `at`, at the end when `at` is null or past the end. A known id is refused.
pub fn submit(q: *Queue, gpa: Allocator, job: *const Job, at: ?usize) Error!bool {
    if (q.find(job.id) != null) {
        log.warn("submit: job {s} is already queued", .{job.id});
        return false;
    }
    var copy = try job.clone(gpa);
    errdefer copy.deinit(gpa);
    copy.state = .waiting;
    copy.held_by = null;
    copy.claimed = null;
    copy.forgetRun();
    copy.cut = null;
    const end = if (job.isGuest()) q.jobs.items.len else q.ownCount();
    try q.jobs.insert(gpa, @min(at orelse end, end), copy);
    return true;
}

/// Swaps the job with the same id for a copy of `job`, in the same place, waiting again and not claimed.
/// A held job stays held.
pub fn replace(q: *Queue, gpa: Allocator, job: *const Job) Error!bool {
    const index = q.find(job.id) orelse {
        log.warn("replace: no job {s}", .{job.id});
        return false;
    };
    var copy = try job.clone(gpa);
    copy.state = .waiting;
    copy.held_by = q.jobs.items[index].held_by;
    copy.claimed = null;
    copy.forgetRun();
    copy.cut = null;
    q.jobs.items[index].deinit(gpa);
    q.jobs.items[index] = copy;
    return true;
}

/// Swaps only the job's `settings`, in any state, so a running render keeps going.
/// `writes` is its new output and `finish` what is done with it, if they changed.
pub fn setSettings(q: *Queue, gpa: Allocator, id: []const u8, text: []const u8, writes: ?[]const u8, finish: ?[]const u8) Error!bool {
    const index = q.find(id) orelse return missing("settings", id);
    try q.jobs.items[index].setSettings(gpa, text, writes, finish);
    return true;
}

/// Drops the job.
pub fn cancel(q: *Queue, gpa: Allocator, id: []const u8) bool {
    q.remove(gpa, q.find(id) orelse return missing("cancel", id));
    return true;
}

/// Drops the job at `index`.
pub fn remove(q: *Queue, gpa: Allocator, index: usize) void {
    var job = q.jobs.orderedRemove(index);
    job.deinit(gpa);
}

/// Moves a waiting job to index `at`, the end when `at` is past it.
pub fn move(q: *Queue, id: []const u8, at: usize) bool {
    const index = q.find(id) orelse return missing("move", id);
    if (q.jobs.items[index].state != .waiting) {
        log.warn("move: job {s} is not waiting", .{id});
        return false;
    }
    const target = @min(at, q.ownCount() -| 1);
    if (target == index) return false;
    const job = q.jobs.orderedRemove(index);
    q.jobs.insertAssumeCapacity(target, job);
    return true;
}

/// Keeps the job from starting while `client` is alive, the last client to hold it counts.
pub fn hold(q: *Queue, client: u32, id: []const u8) bool {
    const index = q.find(id) orelse return missing("hold", id);
    const job = &q.jobs.items[index];
    if (job.held_by == client) return false;
    job.held_by = client;
    return true;
}

/// Lets the job start again, whoever holds it.
pub fn unhold(q: *Queue, id: []const u8) bool {
    const index = q.find(id) orelse return missing("unhold", id);
    const job = &q.jobs.items[index];
    if (job.held_by == null) return false;
    job.held_by = null;
    return true;
}

/// Puts a failed job back at the end, waiting. One that only couldn't be moved is `done` again.
pub fn retry(q: *Queue, id: []const u8) bool {
    const index = q.find(id) orelse return missing("retry", id);
    if (q.jobs.items[index].state != .failed) {
        log.warn("retry: job {s} has not failed", .{id});
        return false;
    }
    if (q.jobs.items[index].error_text) |text| if (std.mem.eql(u8, text, headers_error)) {
        log.warn("retry: job {s} lost its headers, Tachytome queues it again", .{id});
        return false;
    };
    var job = q.jobs.orderedRemove(index);
    if (job.isStuck()) {
        job.state = .done;
    } else {
        job.state = .waiting;
        job.forgetRun();
        job.cut = null;
    }
    job.error_text = null;
    q.jobs.insertAssumeCapacity(q.ownCount(), job);
    return true;
}

/// Marks a rendering job paused, the device it runs on then pauses its ffmpeg.
pub fn pauseJob(q: *Queue, id: []const u8) bool {
    return q.switchRunning("pause", id, .rendering, .paused);
}

/// Marks a paused job rendering again, the device it runs on then resumes its ffmpeg.
pub fn resumeJob(q: *Queue, id: []const u8) bool {
    return q.switchRunning("resume", id, .paused, .rendering);
}

fn switchRunning(q: *Queue, what: []const u8, id: []const u8, from: Job.State, to: Job.State) bool {
    const index = q.find(id) orelse return missing(what, id);
    const job = &q.jobs.items[index];
    if (job.state != from) {
        log.warn("{s}: job {s} is not {t}", .{ what, id, from });
        return false;
    }
    job.state = to;
    return true;
}

/// Puts the job at `index` back in line at the front, a host's before the others of hosts, waiting and running
/// nowhere. A finished cut stays with it. Returns its new index.
pub fn requeueFront(q: *Queue, index: usize) usize {
    var job = q.jobs.orderedRemove(index);
    job.state = .waiting;
    job.forgetRun();
    job.uncut_ms = null;
    job.claimed = null;
    if (job.needsCut()) job.cut = null;
    const front = if (job.isGuest()) q.ownCount() else 0;
    q.jobs.insertAssumeCapacity(front, job);
    return front;
}

/// The device `name` is called `to` now. True when a job was on it or pinned to it.
pub fn renameDevice(q: *Queue, gpa: Allocator, name: []const u8, to: []const u8) Allocator.Error!bool {
    var changed = false;
    for (q.jobs.items) |*job| changed = try job.renameDevice(gpa, name, to) or changed;
    return changed;
}

/// Index of the job of this machine's own that `device` has, cutting to downloading.
pub fn ownOn(q: *const Queue, device: []const u8) ?usize {
    for (q.jobs.items, 0..) |*job, i| {
        if (!job.isGuest() and job.isUnderway() and job.isOn(device)) return i;
    }
    return null;
}

/// Index of the job `device` has, cutting to downloading.
pub fn runningOn(q: *const Queue, device: []const u8) ?usize {
    for (q.jobs.items, 0..) |job, i| {
        if (job.isUnderway() and job.isOn(device)) return i;
    }
    return null;
}

/// How many jobs `device` has.
pub fn countOn(q: *const Queue, device: []const u8) usize {
    var count: usize = 0;
    for (q.jobs.items) |*job| count += @intFromBool(job.isUnderway() and job.isOn(device));
    return count;
}

/// How many jobs of hosts `device` has.
pub fn guestsOn(q: *const Queue, device: []const u8) usize {
    var count: usize = 0;
    for (q.jobs.items) |*job| count += @intFromBool(job.isGuest() and job.isUnderway() and job.isOn(device));
    return count;
}

/// Stops or starts handing out jobs.
pub fn setPaused(q: *Queue, paused: bool) bool {
    if (q.paused == paused) return false;
    q.paused = paused;
    return true;
}

/// `client` takes a rendered job to finish it, only a `done` one that nobody has and that the daemon doesn't finish.
pub fn claim(q: *Queue, client: u32, id: []const u8) bool {
    const index = q.find(id) orelse return missing("claim", id);
    const job = &q.jobs.items[index];
    if (job.state != .done) {
        log.warn("claim: job {s} is not done", .{id});
        return false;
    }
    if (job.claimed != null or job.finish != null) {
        log.info("claim: job {s} is already claimed", .{id});
        return false;
    }
    job.claimed = client;
    return true;
}

/// `client` makes the cut of a `cutting` job that nobody makes yet, at `path`.
pub fn claimCut(q: *Queue, gpa: Allocator, client: u32, id: []const u8, path: []const u8) Error!bool {
    const index = q.find(id) orelse return missing("cut_claim", id);
    const job = &q.jobs.items[index];
    if (job.state != .cutting or !job.needsCut() or job.claimed != null) {
        log.info("cut_claim: job {s} needs no cut", .{id});
        return false;
    }
    try job.startCut(gpa, path);
    job.claimed = client;
    return true;
}

/// The cut `client` made at `path` is there, or with `ok` false can't be made, then the whole input is sent.
pub fn finishCut(q: *Queue, client: u32, id: []const u8, path: []const u8, ok: bool) bool {
    const index = q.find(id) orelse return missing("cut", id);
    const job = &q.jobs.items[index];
    const cut = if (job.cut) |*cut| cut else null;
    // The path tells the cut of an edited job from the one before.
    if (job.state != .cutting or job.claimed != client or cut == null or !std.mem.eql(u8, cut.?.path, path)) {
        log.info("cut: job {s} doesn't wait for {s}", .{ id, path });
        return false;
    }
    job.claimed = null;
    if (ok) {
        cut.?.ready = true;
    } else {
        job.can_cut = false;
        job.cut = null;
    }
    return true;
}

/// Drops a job that `client` has claimed, or one the daemon finished.
pub fn ack(q: *Queue, gpa: Allocator, client: u32, id: []const u8) bool {
    const index = q.find(id) orelse return missing("ack", id);
    if (q.jobs.items[index].finished == null and q.jobs.items[index].claimed != client) {
        log.warn("ack: job {s} is not claimed by {d}", .{ id, client });
        return false;
    }
    q.remove(gpa, index);
    return true;
}

/// Unclaims every job whose claimer is not in `alive`.
pub fn releaseClaims(q: *Queue, alive: []const u32) bool {
    var changed = false;
    for (q.jobs.items) |*job| {
        const claimer = job.claimed orelse continue;
        if (std.mem.indexOfScalar(u32, alive, claimer) != null) continue;
        log.info("job {s}: client {d} is gone, claim released", .{ job.id, claimer });
        job.claimed = null;
        if (job.state == .cutting) job.cut = null;
        changed = true;
    }
    return changed;
}

/// Lets every job start again whose holder is not in `alive`.
pub fn releaseHolds(q: *Queue, alive: []const u32) bool {
    var changed = false;
    for (q.jobs.items) |*job| {
        const holder = job.held_by orelse continue;
        if (std.mem.indexOfScalar(u32, alive, holder) != null) continue;
        log.info("job {s}: client {d} is gone, no longer held", .{ job.id, holder });
        job.held_by = null;
        changed = true;
    }
    return changed;
}

/// Fails every unfinished job that was queued with URL headers, which a restart lost. One that another device
/// has goes on, the device still knows them.
pub fn failLostHeaders(q: *Queue, gpa: Allocator) Error!bool {
    var changed = false;
    for (q.jobs.items) |*job| {
        if (job.state == .done or job.state == .failed) continue;
        if (job.isUnderway() and !job.isOn(constants.local_device_name)) continue;
        if (!job.lostHeaders()) continue;
        try job.setError(gpa, headers_error);
        job.state = .failed;
        job.running_on = null;
        job.pid = null;
        changed = true;
    }
    return changed;
}

/// Whether the job at `index` has to wait for one before it that shares a file with it. A `done` one still
/// counts until its output is moved, a failed one doesn't.
pub fn isBlocked(q: *const Queue, index: usize) bool {
    const job = &q.jobs.items[index];
    for (q.jobs.items[0..index]) |*earlier| {
        if (earlier.state != .failed and earlier.finished == null and job.sharesFile(earlier)) return true;
    }
    return false;
}

/// Whether an unfinished job's output goes to `writes`, spelled like that field.
pub fn willWrite(q: *const Queue, writes: ?[]const u8) bool {
    const wanted = writes orelse return false;
    for (q.jobs.items) |*job| {
        if (job.finished != null or job.state == .failed) continue;
        if (job.writes) |path| if (std.mem.eql(u8, path, wanted)) return true;
    }
    return false;
}

/// Whether a job has `path` as its temp output.
pub fn writesTo(q: *const Queue, path: []const u8) bool {
    for (q.jobs.items) |job| {
        if (std.mem.eql(u8, job.temp, path)) return true;
    }
    return false;
}

/// True when no job is left.
pub fn isEmpty(q: *const Queue) bool {
    return q.jobs.items.len == 0;
}

/// True while a job of this machine's own waits for one to render it.
pub fn hasWaiting(q: *const Queue) bool {
    for (q.jobs.items) |*job| if (job.state == .waiting and !job.isGuest()) return true;
    return false;
}

/// The JSON of `queue.json`, without the jobs of hosts, `Guests` keeps those. Caller frees.
pub fn render(q: *const Queue, gpa: Allocator) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    var jw: Stringify = .{ .writer = &aw.writer };
    try jw.beginObject();
    try jw.objectField("version");
    try jw.write(constants.queue_version);
    try jw.objectField("paused");
    try jw.write(q.paused);
    try jw.objectField("jobs");
    try jw.beginArray();
    for (q.jobs.items) |*job| if (!job.isGuest()) try job.write(&jw);
    try jw.endArray();
    try jw.endObject();
    try aw.writer.writeByte('\n');
    return aw.toOwnedSlice();
}

/// Reads `queue.json` text. A job in it that cannot be read is logged and left out.
pub fn parse(gpa: Allocator, bytes: []const u8) ParseError!Queue {
    var parsed = std.json.parseFromSlice(Value, gpa, bytes, fields.parse_options) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidJson,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidJson;
    const root = parsed.value.object;
    var diag: fields.Diagnostic = .{};
    const version = try fields.int(u32, root, "version", &diag);
    if (version != constants.queue_version) return error.UnsupportedVersion;
    var q: Queue = .{ .paused = try fields.optionalBoolean(root, "paused", &diag) orelse false };
    errdefer q.deinit(gpa);
    for (try fields.array(root, "jobs", &diag), 0..) |item, i| {
        if (item != .object) {
            log.warn("{s}: job {d} is not an object, left out", .{ constants.queue_name, i });
            q.incomplete = true;
            continue;
        }
        const job = Job.fromSaved(parsed.arena.allocator(), item.object, &diag) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                log.warn("{s}: job {d} left out, {t} in {s}", .{ constants.queue_name, i, e, diag.field });
                q.incomplete = true;
                continue;
            },
        };
        if (q.find(job.id) != null) {
            log.warn("{s}: job {s} is there twice, second left out", .{ constants.queue_name, job.id });
            q.incomplete = true;
            continue;
        }
        var copy = try job.clone(gpa);
        errdefer copy.deinit(gpa);
        try q.jobs.append(gpa, copy);
    }
    return q;
}

fn missing(what: []const u8, id: []const u8) bool {
    log.warn("{s}: no job {s}", .{ what, id });
    return false;
}

fn testQueue(gpa: Allocator, ids: []const []const u8) !Queue {
    var q: Queue = .{};
    errdefer q.deinit(gpa);
    for (ids) |id| {
        var buf: [256]u8 = undefined;
        var job = try test_util.job(gpa, test_util.jobText(&buf, id));
        defer job.deinit(gpa);
        _ = try q.submit(gpa, &job, null);
    }
    return q;
}

fn expectOrder(q: *const Queue, ids: []const []const u8) !void {
    try std.testing.expectEqual(ids.len, q.jobs.items.len);
    for (ids, q.jobs.items) |id, job| try std.testing.expectEqualStrings(id, job.id);
}

test "submit adds at the end, at an index, and clamps an index past the end" {
    const gpa = std.testing.allocator;
    var q = try testQueue(gpa, &.{ "a", "b" });
    defer q.deinit(gpa);
    var buf: [256]u8 = undefined;
    var c = try test_util.job(gpa, test_util.jobText(&buf, "c"));
    defer c.deinit(gpa);
    try std.testing.expect(try q.submit(gpa, &c, 0));
    try expectOrder(&q, &.{ "c", "a", "b" });
    var d = try test_util.job(gpa, test_util.jobText(&buf, "d"));
    defer d.deinit(gpa);
    try std.testing.expect(try q.submit(gpa, &d, 99));
    try expectOrder(&q, &.{ "c", "a", "b", "d" });
}

test "submit refuses an id that is already queued" {
    const gpa = std.testing.allocator;
    var q = try testQueue(gpa, &.{"a"});
    defer q.deinit(gpa);
    var buf: [256]u8 = undefined;
    var again = try test_util.job(gpa, test_util.jobText(&buf, "a"));
    defer again.deinit(gpa);
    try std.testing.expect(!try q.submit(gpa, &again, null));
    try expectOrder(&q, &.{"a"});
}

test "submit starts a job waiting whatever the request said" {
    const gpa = std.testing.allocator;
    var q: Queue = .{};
    defer q.deinit(gpa);
    var buf: [256]u8 = undefined;
    var job = try test_util.job(gpa, test_util.jobText(&buf, "a"));
    defer job.deinit(gpa);
    job.state = .done;
    job.held_by = 5;
    job.claimed = 5;
    _ = try q.submit(gpa, &job, null);
    try std.testing.expectEqual(Job.State.waiting, q.jobs.items[0].state);
    try std.testing.expectEqual(@as(?u32, null), q.jobs.items[0].held_by);
    try std.testing.expectEqual(@as(?u32, null), q.jobs.items[0].claimed);
}

test "replace keeps the position and puts the job back to waiting" {
    const gpa = std.testing.allocator;
    var q = try testQueue(gpa, &.{ "a", "b", "c" });
    defer q.deinit(gpa);
    q.jobs.items[1].state = .done;
    q.jobs.items[1].claimed = 4;
    q.jobs.items[1].held_by = 6;
    var next = try test_util.job(gpa,
        \\{"id":"b","owner":2,"args":["new"],"input":{"path":"/v/new.mkv"},"temp":"/t/new","settings":{"x":1}}
    );
    defer next.deinit(gpa);
    try std.testing.expect(try q.replace(gpa, &next));
    try expectOrder(&q, &.{ "a", "b", "c" });
    const job = q.jobs.items[1];
    try std.testing.expectEqual(Job.State.waiting, job.state);
    try std.testing.expectEqual(@as(?u32, null), job.claimed);
    try std.testing.expectEqual(@as(?u32, 6), job.held_by);
    try std.testing.expectEqualStrings("new", job.args[0]);
    try std.testing.expectEqual(@as(u32, 2), job.owner);
}

test "replace of a missing id changes nothing" {
    const gpa = std.testing.allocator;
    var q = try testQueue(gpa, &.{"a"});
    defer q.deinit(gpa);
    var buf: [256]u8 = undefined;
    var other = try test_util.job(gpa, test_util.jobText(&buf, "zz"));
    defer other.deinit(gpa);
    try std.testing.expect(!try q.replace(gpa, &other));
    try expectOrder(&q, &.{"a"});
}

test "cancel removes the job and a missing id changes nothing" {
    const gpa = std.testing.allocator;
    var q = try testQueue(gpa, &.{ "a", "b" });
    defer q.deinit(gpa);
    try std.testing.expect(q.cancel(gpa, "a"));
    try expectOrder(&q, &.{"b"});
    try std.testing.expect(!q.cancel(gpa, "a"));
}

test "move goes to an index, clamps past the end, and ignores the same place" {
    const gpa = std.testing.allocator;
    var q = try testQueue(gpa, &.{ "a", "b", "c", "d" });
    defer q.deinit(gpa);
    try std.testing.expect(q.move("d", 0));
    try expectOrder(&q, &.{ "d", "a", "b", "c" });
    try std.testing.expect(q.move("d", 1000));
    try expectOrder(&q, &.{ "a", "b", "c", "d" });
    try std.testing.expect(!q.move("d", 1000));
    try std.testing.expect(!q.move("b", 1));
    try std.testing.expect(!q.move("nope", 0));
    try expectOrder(&q, &.{ "a", "b", "c", "d" });
}

test "move only moves a waiting job" {
    const gpa = std.testing.allocator;
    var q = try testQueue(gpa, &.{ "a", "b" });
    defer q.deinit(gpa);
    q.jobs.items[1].state = .rendering;
    try std.testing.expect(!q.move("b", 0));
    try expectOrder(&q, &.{ "a", "b" });
}

test "hold and unhold toggle and report no change when already so" {
    const gpa = std.testing.allocator;
    var q = try testQueue(gpa, &.{"a"});
    defer q.deinit(gpa);
    try std.testing.expect(q.hold(10, "a"));
    try std.testing.expectEqual(@as(?u32, 10), q.jobs.items[0].held_by);
    try std.testing.expect(!q.hold(10, "a"));
    try std.testing.expect(q.unhold("a"));
    try std.testing.expect(!q.unhold("a"));
    try std.testing.expect(!q.hold(10, "nope"));
}

test "releaseHolds frees the holds of clients that are not alive, the last holder counts" {
    const gpa = std.testing.allocator;
    var q = try testQueue(gpa, &.{ "a", "b" });
    defer q.deinit(gpa);
    _ = q.hold(10, "a");
    _ = q.hold(10, "b");
    try std.testing.expect(q.hold(11, "b"));
    try std.testing.expect(!q.releaseHolds(&.{ 10, 11 }));
    try std.testing.expect(q.releaseHolds(&.{11}));
    try std.testing.expectEqual(@as(?u32, null), q.jobs.items[0].held_by);
    try std.testing.expectEqual(@as(?u32, 11), q.jobs.items[1].held_by);
}

test "a job an older version left held starts again" {
    const gpa = std.testing.allocator;
    var q = try parse(gpa,
        \\{"version":1,"jobs":[{"id":"a","owner":7,"args":[],"input":{"path":"p"},"temp":"t","state":"waiting","held":true,"claimed":null}]}
    );
    defer q.deinit(gpa);
    try std.testing.expectEqual(@as(?u32, null), q.jobs.items[0].held_by);
}

test "setSettings swaps the settings and leaves a running job running" {
    const gpa = std.testing.allocator;
    var q = try testQueue(gpa, &.{"a"});
    defer q.deinit(gpa);
    q.jobs.items[0].state = .rendering;
    try std.testing.expect(try q.setSettings(gpa, "a", "{\"output_file\":\"/o/b.mkv\"}", "/o/b.mkv", null));
    try std.testing.expectEqualStrings("/o/b.mkv", q.jobs.items[0].writes.?);
    try std.testing.expectEqualStrings("{\"output_file\":\"/o/b.mkv\"}", q.jobs.items[0].settings.?);
    try std.testing.expectEqual(.rendering, q.jobs.items[0].state);
    try std.testing.expect(!try q.setSettings(gpa, "nope", "{}", null, null));
}

test "retry sends a failed job to the end, waiting, without its error" {
    const gpa = std.testing.allocator;
    var q = try testQueue(gpa, &.{ "a", "b", "c" });
    defer q.deinit(gpa);
    q.jobs.items[0].state = .failed;
    try q.jobs.items[0].setError(gpa, "boom");
    try std.testing.expect(q.retry("a"));
    try expectOrder(&q, &.{ "b", "c", "a" });
    try std.testing.expectEqual(Job.State.waiting, q.jobs.items[2].state);
    try std.testing.expectEqual(@as(?[]const u8, null), q.jobs.items[2].error_text);
}

test "retry refuses a job that lost its headers, it would run without them" {
    const gpa = std.testing.allocator;
    var q = try testQueue(gpa, &.{ "a", "b" });
    defer q.deinit(gpa);
    q.jobs.items[0].state = .failed;
    try q.jobs.items[0].setError(gpa, headers_error);
    try std.testing.expect(!q.retry("a"));
    try expectOrder(&q, &.{ "a", "b" });
}

test "retry ignores a job that has not failed and a missing id" {
    const gpa = std.testing.allocator;
    var q = try testQueue(gpa, &.{ "a", "b" });
    defer q.deinit(gpa);
    try std.testing.expect(!q.retry("a"));
    try std.testing.expect(!q.retry("nope"));
    try expectOrder(&q, &.{ "a", "b" });
}

test "queue pause and resume report only real changes" {
    var q: Queue = .{};
    try std.testing.expect(!q.setPaused(false));
    try std.testing.expect(q.setPaused(true));
    try std.testing.expect(!q.setPaused(true));
    try std.testing.expect(q.paused);
    try std.testing.expect(q.setPaused(false));
}

test "claim takes only a done job nobody has claimed" {
    const gpa = std.testing.allocator;
    var q = try testQueue(gpa, &.{ "a", "b" });
    defer q.deinit(gpa);
    try std.testing.expect(!q.claim(10, "a"));
    try std.testing.expect(!q.claim(10, "nope"));
    q.jobs.items[0].state = .done;
    try std.testing.expect(q.claim(10, "a"));
    try std.testing.expectEqual(@as(?u32, 10), q.jobs.items[0].claimed);
    try std.testing.expect(!q.claim(11, "a"));
    try std.testing.expect(!q.claim(10, "a"));
    try std.testing.expectEqual(@as(?u32, 10), q.jobs.items[0].claimed);
}

test "ack drops a job only for the client that claimed it" {
    const gpa = std.testing.allocator;
    var q = try testQueue(gpa, &.{ "a", "b" });
    defer q.deinit(gpa);
    q.jobs.items[0].state = .done;
    try std.testing.expect(!q.ack(gpa, 10, "a"));
    _ = q.claim(10, "a");
    try std.testing.expect(!q.ack(gpa, 11, "a"));
    try std.testing.expect(!q.ack(gpa, 10, "b"));
    try std.testing.expect(!q.ack(gpa, 10, "nope"));
    try expectOrder(&q, &.{ "a", "b" });
    try std.testing.expect(q.ack(gpa, 10, "a"));
    try expectOrder(&q, &.{"b"});
}

test "releaseClaims frees the claims of clients that are not alive" {
    const gpa = std.testing.allocator;
    var q = try testQueue(gpa, &.{ "a", "b", "c" });
    defer q.deinit(gpa);
    for (q.jobs.items) |*job| job.state = .done;
    _ = q.claim(10, "a");
    _ = q.claim(11, "b");
    try std.testing.expect(q.releaseClaims(&.{11}));
    try std.testing.expectEqual(@as(?u32, null), q.jobs.items[0].claimed);
    try std.testing.expectEqual(@as(?u32, 11), q.jobs.items[1].claimed);
    try std.testing.expect(!q.releaseClaims(&.{11}));
    try std.testing.expect(q.releaseClaims(&.{}));
    try std.testing.expectEqual(@as(?u32, null), q.jobs.items[1].claimed);
}

test "queue.json round trips every field and a nested settings object" {
    const gpa = std.testing.allocator;
    var q: Queue = .{ .paused = true };
    defer q.deinit(gpa);
    var a = try test_util.job(gpa,
        \\{"id":"a","owner":3,"args":["ffmpeg","-i","{input}","{output}"],"input":{"path":"/v/a.mkv"},"temp":"/t/a","needs":{"encoder":"libx264","features":[]},"device":"phone","settings":{"o":{"p":[1,2.5,{"q":"\u00e9\n"}],"r":null},"s":false}}
    );
    defer a.deinit(gpa);
    var b = try test_util.job(gpa,
        \\{"id":"b","owner":3,"args":["ffmpeg"],"input":{"url":"https://x/v","headers":["Cookie: secret"]},"temp":"/t/b"}
    );
    defer b.deinit(gpa);
    _ = try q.submit(gpa, &a, null);
    _ = try q.submit(gpa, &b, null);
    q.jobs.items[0].state = .done;
    q.jobs.items[0].claimed = 9;
    q.jobs.items[1].held_by = 6;
    const first = try q.render(gpa);
    defer gpa.free(first);
    try std.testing.expect(std.mem.indexOf(u8, first, "secret") == null);
    var back = try parse(gpa, first);
    defer back.deinit(gpa);
    const second = try back.render(gpa);
    defer gpa.free(second);
    try std.testing.expectEqualStrings(first, second);
    try std.testing.expect(back.paused);
    try std.testing.expectEqualStrings(q.jobs.items[0].settings.?, back.jobs.items[0].settings.?);
    try std.testing.expectEqual(Job.State.done, back.jobs.items[0].state);
    try std.testing.expectEqual(@as(?u32, 9), back.jobs.items[0].claimed);
    try std.testing.expectEqual(@as(?u32, 6), back.jobs.items[1].held_by);
    try std.testing.expect(back.jobs.items[1].input.url.had_headers);
    try std.testing.expectEqual(@as(usize, 0), back.jobs.items[1].input.url.headers.len);
}

test "an empty queue renders and reads back" {
    const gpa = std.testing.allocator;
    var q: Queue = .{};
    defer q.deinit(gpa);
    const text = try q.render(gpa);
    defer gpa.free(text);
    try std.testing.expectEqualStrings("{\"version\":1,\"paused\":false,\"jobs\":[]}\n", text);
    var back = try parse(gpa, text);
    defer back.deinit(gpa);
    try std.testing.expect(back.isEmpty());
}

test "parse refuses bad files and leaves out bad jobs" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.InvalidJson, parse(gpa, "{"));
    try std.testing.expectError(error.InvalidJson, parse(gpa, "[]"));
    try std.testing.expectError(error.UnsupportedVersion, parse(gpa, "{\"version\":2,\"jobs\":[]}"));
    try std.testing.expectError(error.MissingField, parse(gpa, "{\"jobs\":[]}"));
    try std.testing.expectError(error.MissingField, parse(gpa, "{\"version\":1}"));
    var q = try parse(gpa,
        \\{"version":1,"paused":false,"jobs":[1,{"id":"x"},
        \\{"id":"ok","owner":1,"args":[],"input":{"path":"p"},"temp":"t","state":"waiting"},
        \\{"id":"ok","owner":1,"args":[],"input":{"path":"p"},"temp":"t","state":"waiting"},
        \\{"id":"bad","owner":1,"args":[],"input":{"path":"p"},"temp":"t","state":"flying"}]}
    );
    defer q.deinit(gpa);
    try expectOrder(&q, &.{"ok"});
    try std.testing.expect(q.incomplete);
}

test "every state in the design is read back" {
    const gpa = std.testing.allocator;
    const names = [_][]const u8{ "waiting", "cutting", "uploading", "rendering", "paused", "downloading", "done", "failed" };
    for (names) |name| {
        const text = try std.fmt.allocPrint(gpa, "{{\"version\":1,\"jobs\":[{{\"id\":\"a\",\"owner\":1,\"args\":[],\"input\":{{\"path\":\"p\"}},\"temp\":\"t\",\"state\":\"{s}\"}}]}}", .{name});
        defer gpa.free(text);
        var q = try parse(gpa, text);
        defer q.deinit(gpa);
        try std.testing.expectEqualStrings(name, @tagName(q.jobs.items[0].state));
    }
}

test "failLostHeaders fails unfinished jobs that had headers and keeps the others" {
    const gpa = std.testing.allocator;
    var q = try parse(gpa,
        \\{"version":1,"jobs":[
        \\{"id":"a","owner":1,"args":[],"input":{"url":"u","had_headers":true},"temp":"t","state":"waiting"},
        \\{"id":"b","owner":1,"args":[],"input":{"url":"u","had_headers":false},"temp":"t","state":"waiting"},
        \\{"id":"c","owner":1,"args":[],"input":{"url":"u","had_headers":true},"temp":"t","state":"rendering","running_on":"local"},
        \\{"id":"d","owner":1,"args":[],"input":{"url":"u","had_headers":true},"temp":"t","state":"done"},
        \\{"id":"e","owner":1,"args":[],"input":{"path":"p"},"temp":"t","state":"waiting"}]}
    );
    defer q.deinit(gpa);
    try std.testing.expect(try q.failLostHeaders(gpa));
    try std.testing.expectEqual(Job.State.failed, q.jobs.items[0].state);
    try std.testing.expectEqualStrings("headers", q.jobs.items[0].error_text.?);
    try std.testing.expectEqual(Job.State.waiting, q.jobs.items[1].state);
    try std.testing.expectEqual(Job.State.failed, q.jobs.items[2].state);
    try std.testing.expectEqual(@as(?[]const u8, null), q.jobs.items[2].running_on);
    try std.testing.expectEqual(Job.State.done, q.jobs.items[3].state);
    try std.testing.expectEqual(Job.State.waiting, q.jobs.items[4].state);
    try std.testing.expect(!try q.failLostHeaders(gpa));
}

test "pause and resume switch only a running job" {
    const gpa = std.testing.allocator;
    var q = try testQueue(gpa, &.{ "a", "b" });
    defer q.deinit(gpa);
    try std.testing.expect(!q.pauseJob("a"));
    try std.testing.expect(!q.resumeJob("a"));
    q.jobs.items[0].state = .rendering;
    try std.testing.expect(!q.resumeJob("a"));
    try std.testing.expect(q.pauseJob("a"));
    try std.testing.expectEqual(Job.State.paused, q.jobs.items[0].state);
    try std.testing.expect(!q.pauseJob("a"));
    try std.testing.expect(q.resumeJob("a"));
    try std.testing.expectEqual(Job.State.rendering, q.jobs.items[0].state);
    try std.testing.expect(!q.pauseJob("nope"));
}

fn addGuest(q: *Queue, gpa: Allocator, id: []const u8) !void {
    var buf: [256]u8 = undefined;
    var job = try test_util.job(gpa, test_util.jobText(&buf, id));
    defer job.deinit(gpa);
    job.guest_of = "desk";
    try std.testing.expect(try q.submit(gpa, &job, null));
    // It isn't the test's to free.
    job.guest_of = null;
}

test "the jobs of hosts stay behind this machine's own and out of queue.json" {
    const gpa = std.testing.allocator;
    var q = try testQueue(gpa, &.{ "a", "b" });
    defer q.deinit(gpa);
    try addGuest(&q, gpa, "x");
    try addGuest(&q, gpa, "y");
    var buf: [256]u8 = undefined;
    var job = try test_util.job(gpa, test_util.jobText(&buf, "c"));
    defer job.deinit(gpa);
    try std.testing.expect(try q.submit(gpa, &job, 99));
    try expectOrder(&q, &.{ "a", "b", "c", "x", "y" });
    try std.testing.expect(q.move("a", 99));
    try expectOrder(&q, &.{ "b", "c", "a", "x", "y" });
    q.jobs.items[0].state = .failed;
    try std.testing.expect(q.retry("b"));
    try expectOrder(&q, &.{ "c", "a", "b", "x", "y" });
    try std.testing.expectEqual(3, q.requeueFront(4));
    try expectOrder(&q, &.{ "c", "a", "b", "y", "x" });

    q.jobs.items[3].state = .rendering;
    try q.jobs.items[3].setRunningOn(gpa, "local");
    try std.testing.expectEqual(3, q.runningOn("local"));
    try std.testing.expectEqual(null, q.ownOn("local"));
    const text = try q.render(gpa);
    defer gpa.free(text);
    try std.testing.expect(std.mem.find(u8, text, "\"id\":\"b\"") != null);
    try std.testing.expect(std.mem.find(u8, text, "\"id\":\"x\"") == null);
    try std.testing.expect(try q.renameDevice(gpa, "desk", "tower"));
    try std.testing.expectEqualStrings("tower", q.jobs.items[4].guest_of.?);
}

test "requeueFront puts a job first, waiting and running nowhere" {
    const gpa = std.testing.allocator;
    var q = try testQueue(gpa, &.{ "a", "b", "c" });
    defer q.deinit(gpa);
    q.jobs.items[2].state = .paused;
    q.jobs.items[2].running_on = constants.local_device_name;
    q.jobs.items[2].pid = 42;
    try std.testing.expectEqual(@as(?usize, 2), q.runningOn(constants.local_device_name));
    _ = q.requeueFront(2);
    try expectOrder(&q, &.{ "c", "a", "b" });
    const job = q.jobs.items[0];
    try std.testing.expectEqual(Job.State.waiting, job.state);
    try std.testing.expectEqual(@as(?[]const u8, null), job.running_on);
    try std.testing.expectEqual(@as(?u32, null), job.pid);
    try std.testing.expectEqual(@as(?usize, null), q.runningOn(constants.local_device_name));
}

test "replace and submit never keep a pid or a device from the request" {
    const gpa = std.testing.allocator;
    var q = try testQueue(gpa, &.{"a"});
    defer q.deinit(gpa);
    q.jobs.items[0].state = .rendering;
    q.jobs.items[0].running_on = constants.local_device_name;
    q.jobs.items[0].pid = 42;
    var buf: [256]u8 = undefined;
    var next = try test_util.job(gpa, test_util.jobText(&buf, "a"));
    defer next.deinit(gpa);
    next.pid = 7;
    try std.testing.expect(try q.replace(gpa, &next));
    try std.testing.expectEqual(Job.State.waiting, q.jobs.items[0].state);
    try std.testing.expectEqual(@as(?u32, null), q.jobs.items[0].pid);
    try std.testing.expectEqual(@as(?[]const u8, null), q.jobs.items[0].running_on);
}

test "a restart leaves a job alone that another device has, though its headers are lost" {
    const gpa = std.testing.allocator;
    var q = try parse(gpa,
        \\{"version":1,"jobs":[
        \\{"id":"away","owner":1,"args":[],"input":{"url":"u","had_headers":true},"temp":"t","state":"rendering","running_on":"phone"},
        \\{"id":"here","owner":1,"args":[],"input":{"url":"u","had_headers":true},"temp":"t","state":"waiting"}]}
    );
    defer q.deinit(gpa);
    try std.testing.expect(try q.failLostHeaders(gpa));
    try std.testing.expectEqual(Job.State.rendering, q.jobs.items[0].state);
    try std.testing.expectEqual(Job.State.failed, q.jobs.items[1].state);
}

fn cuttingQueue(gpa: Allocator) !Queue {
    return parse(gpa,
        \\{"version":1,"jobs":[{"id":"a","owner":7,"args":[],"input":{"path":"/v/a.mkv"},"temp":"t","can_cut":true,"state":"cutting","running_on":"phone"}]}
    );
}

test "one client makes a cut, which is sent once it's there and stays when the job goes back in line" {
    const gpa = std.testing.allocator;
    var q = try cuttingQueue(gpa);
    defer q.deinit(gpa);
    const job = &q.jobs.items[0];
    try std.testing.expect(!q.finishCut(7, "a", "/t/cut.mkv", true));
    try std.testing.expect(try q.claimCut(gpa, 7, "a", "/t/cut.mkv"));
    try std.testing.expect(!try q.claimCut(gpa, 8, "a", "/t/other.mkv"));
    try std.testing.expectEqualStrings("/v/a.mkv", job.fileToSend().?);
    try std.testing.expect(!q.finishCut(8, "a", "/t/cut.mkv", true));
    try std.testing.expect(!q.finishCut(7, "a", "/t/old.mkv", true));
    try std.testing.expect(q.finishCut(7, "a", "/t/cut.mkv", true));
    try std.testing.expect(!job.needsCut());
    try std.testing.expectEqual(null, job.claimed);
    _ = q.requeueFront(0);
    try std.testing.expectEqualStrings("/t/cut.mkv", job.fileToSend().?);
    const text = try q.render(gpa);
    defer gpa.free(text);
    var back = try parse(gpa, text);
    defer back.deinit(gpa);
    try std.testing.expectEqualStrings("/t/cut.mkv", back.jobs.items[0].fileToSend().?);
}

test "a cut that can't be made sends the whole input, one whose client is gone can be made again" {
    const gpa = std.testing.allocator;
    var q = try cuttingQueue(gpa);
    defer q.deinit(gpa);
    const job = &q.jobs.items[0];
    try std.testing.expect(try q.claimCut(gpa, 7, "a", "/t/cut.mkv"));
    try std.testing.expect(q.releaseClaims(&.{8}));
    try std.testing.expect(job.cut == null);
    try std.testing.expect(!q.finishCut(7, "a", "/t/cut.mkv", true));
    try std.testing.expect(try q.claimCut(gpa, 8, "a", "/t/cut2.mkv"));
    try std.testing.expect(q.finishCut(8, "a", "/t/cut2.mkv", false));
    try std.testing.expect(!job.needsCut());
    try std.testing.expectEqualStrings("/v/a.mkv", job.fileToSend().?);
}

test "a cut that isn't finished is forgotten when the job goes back in line or is replaced" {
    const gpa = std.testing.allocator;
    var q = try cuttingQueue(gpa);
    defer q.deinit(gpa);
    try std.testing.expect(try q.claimCut(gpa, 7, "a", "/t/cut.mkv"));
    _ = q.requeueFront(0);
    try std.testing.expect(q.jobs.items[0].cut == null and q.jobs.items[0].claimed == null and q.jobs.items[0].needsCut());
    q.jobs.items[0].state = .cutting;
    try std.testing.expect(try q.claimCut(gpa, 7, "a", "/t/cut.mkv"));
    var buf: [256]u8 = undefined;
    var next = try test_util.job(gpa, test_util.jobText(&buf, "a"));
    defer next.deinit(gpa);
    try std.testing.expect(try q.replace(gpa, &next));
    try std.testing.expect(!q.finishCut(7, "a", "/t/cut.mkv", true));
}

test "a job the daemon finishes can't be claimed, blocks others until it's moved and anybody can ack it" {
    const gpa = std.testing.allocator;
    var q: Queue = .{};
    defer q.deinit(gpa);
    const text =
        \\{"id":"a","owner":1,"args":[],"input":{"path":"p"},"temp":"t","reads":"/v/a","writes":"/o/a","finish":{"output":"/o/a","sources":[]}}
    ;
    var a = try test_util.job(gpa, text);
    defer a.deinit(gpa);
    var b = try test_util.job(gpa, "{\"id\":\"b\",\"owner\":1,\"args\":[],\"input\":{\"path\":\"p\"},\"temp\":\"u\",\"reads\":\"/o/a\"}");
    defer b.deinit(gpa);
    _ = try q.submit(gpa, &a, null);
    _ = try q.submit(gpa, &b, null);
    q.jobs.items[0].state = .done;
    try std.testing.expect(!q.claim(1, "a") and !q.ack(gpa, 1, "a"));
    try std.testing.expect(q.isBlocked(1));
    q.jobs.items[0].finished = .{ .output_size = 1, .render_s = 1 };
    try std.testing.expect(!q.isBlocked(1));
    try std.testing.expect(q.ack(gpa, 2, "a"));
}
