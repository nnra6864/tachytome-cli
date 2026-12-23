//! Hands waiting jobs to the devices that are free, `local` included.

const std = @import("std");
const constants = @import("constants.zig");
const Hub = @import("Hub.zig");
const Job = @import("Job.zig");
const Link = @import("Link.zig");
const Links = @import("Links.zig");
const Local = @import("Local.zig");
const log = @import("log.zig");
const recovery = @import("recovery.zig");
const schedule = @import("schedule.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Call every tick, after everything that changes the queue. Before the first `devices` request there is only
/// `local`, and without `links` other devices never get anything.
pub fn run(io: Io, hub: *Hub, local: *Local, links: ?*Links, jobs_dir: Io.Dir, now_ms: i64) void {
    if (!schedule.anyWaiting(&hub.queue)) return;
    var arena: std.heap.ArenaAllocator = .init(hub.gpa);
    defer arena.deinit();
    pass(arena.allocator(), io, hub, local, links, jobs_dir, now_ms) catch |e| log.err("cannot schedule: {t}", .{e});
}

fn pass(arena: Allocator, io: Io, hub: *Hub, local: *Local, links: ?*Links, jobs_dir: Io.Dir, now_ms: i64) Allocator.Error!void {
    const config = hub.devices.config;
    const list_known = config.list.len > 0;
    const targets = try arena.alloc(?*Link, @max(config.list.len, 1));
    const slots = try arena.alloc(schedule.Slot, targets.len);
    const local_slot: schedule.Slot = .{
        .name = constants.local_device_name,
        .caps = hub.devices.local,
        .guest_caps = hub.devices.offered(),
        .takes_guests = hub.options.farm_renders,
        .room = @intFromBool(hub.pause == .off and local.isFree() and !hub.hasGuest()),
    };
    targets[0] = null;
    slots[0] = local_slot;
    for (config.list, 0..) |entry, i| {
        targets[i] = null;
        if (std.mem.eql(u8, entry.name, constants.local_device_name)) {
            slots[i] = local_slot;
            slots[i].on = entry.on;
            continue;
        }
        const remote = &hub.devices.remotes[i];
        if (links) |l| targets[i] = l.findNamed(entry.name);
        slots[i] = .{
            .name = entry.name,
            .caps = remote.caps,
            .on = entry.on and remote.paired and remote.state != .unpaired,
            .room = if (remote.state == .idle and targets[i] != null and targets[i].?.isFree()) remote.slots -| hub.queue.countOn(entry.name) else 0,
            .is_unreachable = remote.is_unreachable,
            .id = remote.profile.id,
            .machines = remote.profile.machines,
        };
        if (config.on_unreachable == .stop and hub.queue.hasWaiting() and slots[i].on and remote.is_unreachable and !remote.paused_queue and !hub.queue.paused) {
            // Once per outage, so resuming the queue goes on with the others.
            remote.paused_queue = true;
            log.warn("queue paused, device {s} can't be reached", .{entry.name});
            hub.queue_dirty = hub.queue.setPaused(true) or hub.queue_dirty;
        }
    }
    const plan = try schedule.plan(arena, hub.gpa, &hub.queue, slots, .{
        .list_known = list_known,
        .own_id = if (links) |l| l.shared.own_id else "",
        .grace_s = config.grace_s,
        .now_ms = now_ms,
    });
    if (plan.failed) hub.queue_dirty = true;
    for (plan.starts) |start| {
        if (targets[start.slot]) |link| {
            const job = &hub.queue.jobs.items[start.job];
            if (job.needsCut() and hub.clients.alive.items.len > 0) {
                try waitForCut(io, hub, link.name, jobs_dir, job);
            } else {
                give(io, hub, link, jobs_dir, job, config.grace_s);
            }
        } else {
            local.start(io, hub, jobs_dir, start.job);
        }
    }
}

/// Keeps the device `name` for the job while a client makes its cut, `errands` goes on from there.
fn waitForCut(io: Io, hub: *Hub, name: []const u8, jobs_dir: Io.Dir, job: *Job) Allocator.Error!void {
    try job.setRunningOn(hub.gpa, name);
    job.state = .cutting;
    job.claimed = null;
    job.uncut_ms = null;
    job.out_of_reach_ms = null;
    hub.queue_dirty = true;
    hub.devices_dirty = true;
    log.info("job {s}: needs its cut for {s}", .{ job.id, name });
    hub.report(io, jobs_dir, job.id, .{ .state = .cutting, .device = name });
}

/// Sends `job` to the free `link`, or fails it.
pub fn give(io: Io, hub: *Hub, link: *Link, jobs_dir: Io.Dir, job: *Job, grace_s: u32) void {
    hub.queue_dirty = true;
    hub.devices_dirty = true;
    // Whatever an older try left there.
    recovery.deleteFile(io, job.temp);
    giveTo(hub, link, job, grace_s) catch |e| {
        log.warn("job {s}: cannot send it to {s}: {t}", .{ job.id, link.name, e });
        job.state = .failed;
        job.running_on = null;
        job.setError(hub.gpa, constants.transfer_error) catch |oom| log.err("job {s}: {t}", .{ job.id, oom });
        var buffer: [128]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, "cannot send the input: {t}", .{e}) catch "cannot send the input";
        hub.report(io, jobs_dir, job.id, .{ .state = .failed, .device = link.name, .error_text = constants.transfer_error, .log = text });
        return;
    };
    // A URL has nothing to upload.
    job.state = if (job.input == .url) .rendering else .uploading;
    job.pid = null;
    job.out_of_reach_ms = null;
    log.info("job {s}: given to {s}", .{ job.id, link.name });
    hub.report(io, jobs_dir, job.id, .{ .state = job.state, .device = link.name });
}

fn giveTo(hub: *Hub, link: *Link, job: *Job, grace_s: u32) !void {
    try job.setRunningOn(hub.gpa, link.name);
    link.give(job, grace_s, .offering) catch |e| {
        if (e != error.FileNotFound or job.cut == null) return e;
        log.warn("job {s}: its cut is gone, sending the whole input", .{job.id});
        job.cut = null;
        try link.give(job, grace_s, .offering);
    };
}

const test_util = @import("test_util.zig");

test "an unreachable device pauses the queue once per outage with unreachable stop, never with next" {
    const gpa = std.testing.allocator;
    var hub = Hub.init(gpa, false);
    defer hub.deinit();
    var local = Local.init(gpa);
    defer local.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [256]u8 = undefined;
    var job = try test_util.job(gpa, test_util.jobText(&buffer, "a"));
    defer job.deinit(gpa);
    const list = [_]@import("Devices.zig").Entry{.{ .name = "phone", .addresses = &.{"p"}, .on = true }};
    _ = try hub.devices.set(gpa, .{ .list = &list });
    hub.devices.remotes[0].paired = true;
    _ = hub.devices.apply(gpa, "phone", .{ .is_unreachable = true });
    const tick = struct {
        fn tick(h: *Hub, l: *Local, dir: Io.Dir) bool {
            run(std.testing.io, h, l, null, dir, 0);
            return h.queue.paused;
        }
    }.tick;
    try std.testing.expect(!tick(&hub, &local, tmp.dir));

    _ = try hub.devices.set(gpa, .{ .list = &list, .on_unreachable = .stop });
    try std.testing.expect(!tick(&hub, &local, tmp.dir));
    _ = try hub.queue.submit(gpa, &job, null);
    try std.testing.expect(tick(&hub, &local, tmp.dir));
    _ = hub.queue.setPaused(false);
    try std.testing.expect(!tick(&hub, &local, tmp.dir));
    // Back, then away again.
    _ = hub.devices.apply(gpa, "phone", .{ .state = .idle });
    try std.testing.expect(!tick(&hub, &local, tmp.dir));
    _ = hub.devices.apply(gpa, "phone", .{ .is_unreachable = true });
    try std.testing.expect(tick(&hub, &local, tmp.dir));
}
