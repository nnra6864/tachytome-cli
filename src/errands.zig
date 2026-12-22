//! Keeps the queue and the jobs on other devices together: what the devices report goes into the queue and
//! `jobs/<id>.json`, and a job that was cancelled, replaced or is out of reach for too long is taken back.

const std = @import("std");
const constants = @import("constants.zig");
const dispatch = @import("dispatch.zig");
const Errand = @import("Errand.zig");
const Hub = @import("Hub.zig");
const Job = @import("Job.zig");
const job_file = @import("job_file.zig");
const Link = @import("Link.zig");
const Links = @import("Links.zig");
const log = @import("log.zig");
const Queue = @import("Queue.zig");
const recovery = @import("recovery.zig");

const Io = std.Io;

/// Call every tick, after `Links.poll` and before jobs are handed out.
pub fn poll(io: Io, hub: *Hub, links: *Links, jobs_dir: Io.Dir, now_ms: i64) void {
    for (links.list.items) |link| endUnwanted(io, hub, link);
    var i: usize = 0;
    while (i < hub.queue.jobs.items.len) : (i += 1) {
        const job = &hub.queue.jobs.items[i];
        if (!job.isUnderway() or job.isOn(constants.local_device_name)) continue;
        if (follow(io, hub, links, jobs_dir, job, now_ms)) continue;
        giveBack(hub, i);
    }
    for (links.list.items) |link| link.dropUnwanted(&hub.queue);
}

/// Ends the errand of a job that was cancelled or replaced, or whose device is being unpaired.
fn endUnwanted(io: Io, hub: *Hub, link: *Link) void {
    var check: struct { io: Io, link: *Link, q: *const Queue, unwanted: bool = false } = .{ .io = io, .link = link, .q = &hub.queue };
    link.withErrand(&check, struct {
        fn use(c: anytype, errand: *Errand) void {
            if (!c.link.isLeaving()) if (c.q.find(errand.id)) |index| {
                const job = &c.q.jobs.items[index];
                if (job.isUnderway() and job.isOn(c.link.name)) return;
            };
            c.unwanted = true;
            log.info("job {s}: taken back from {s}", .{ errand.id, c.link.name });
            recovery.deleteFile(c.io, errand.temp);
        }
    }.use);
    if (check.unwanted) end(hub, link);
}

/// Follows a job another device has. False when it has to go back in line.
fn follow(io: Io, hub: *Hub, links: *Links, jobs_dir: Io.Dir, job: *Job, now_ms: i64) bool {
    const name = job.running_on.?;
    const link = links.findNamed(name) orelse {
        if (!links.remote) {
            log.info("job {s}: remote is off, taken back from {s}", .{ job.id, name });
            return false;
        }
        // Without a list yet, the device may still come.
        if (hub.devices.config.list.len > 0 and !isPaired(hub, name)) {
            log.info("job {s}: {s} is not in the list or not paired any more", .{ job.id, name });
            return false;
        }
        return !isGone(hub, job, name, now_ms);
    };
    if (job.state == .cutting) return awaitCut(io, hub, link, jobs_dir, job, now_ms);
    if (!link.hasErrand(job.id)) {
        if (link.hasAnyErrand()) return false;
        link.give(job, hub.devices.config.grace_s, .asking) catch |e| {
            log.warn("job {s}: cannot ask {s} about it: {t}", .{ job.id, name, e });
            return false;
        };
    }
    var news: News = .{ .io = io, .hub = hub, .jobs_dir = jobs_dir, .job = job };
    link.withErrand(&news, News.take);
    switch (news.phase) {
        .done => {
            // `running_on` stays, so the device keeps its copy until the job is acknowledged.
            end(hub, link);
            return true;
        },
        .failed => {
            recovery.deleteFile(io, job.temp);
            job.running_on = null;
            end(hub, link);
            return true;
        },
        .returned => {
            recovery.deleteFile(io, job.temp);
            end(hub, link);
            return false;
        },
        else => {},
    }
    if (link.isConnected()) {
        job.out_of_reach_ms = null;
        return true;
    }
    if (!isGone(hub, job, name, now_ms)) return true;
    recovery.deleteFile(io, job.temp);
    end(hub, link);
    return false;
}

/// Gives `link` the job once its cut is there or nobody makes one. False when it has to go back in line.
fn awaitCut(io: Io, hub: *Hub, link: *Link, jobs_dir: Io.Dir, job: *Job, now_ms: i64) bool {
    if (!link.isConnected()) return !isGone(hub, job, link.name, now_ms);
    job.out_of_reach_ms = null;
    if (job.needsCut() and isCutComing(hub, job, now_ms)) return true;
    if (link.isFree()) dispatch.give(io, hub, link, jobs_dir, job, hub.devices.config.grace_s);
    return true;
}

fn isCutComing(hub: *const Hub, job: *Job, now_ms: i64) bool {
    if (job.claimed != null) {
        job.uncut_ms = null;
        return true;
    }
    if (job.uncut_ms == null) job.uncut_ms = now_ms;
    if (hub.clients.alive.items.len > 0 and now_ms - job.uncut_ms.? < constants.cut_claim_wait_ms) return true;
    log.info("job {s}: no client makes its cut, sending the whole input", .{job.id});
    return false;
}

/// What an errand has to say about its job.
const News = struct {
    io: Io,
    hub: *Hub,
    jobs_dir: Io.Dir,
    job: *Job,
    phase: Errand.Phase = .asking,

    fn take(news: *News, errand: *Errand) void {
        const job = news.job;
        const paused = job.state == .paused;
        if (paused != errand.want_paused) log.info("job {s}: {s} on {s}", .{ job.id, if (paused) "paused" else "resumed", job.running_on.? });
        errand.want_paused = paused;
        news.phase = errand.phase;
        if (!errand.changed) return;
        errand.changed = false;
        const state: Job.State = switch (errand.phase) {
            .offering, .asking, .returned => return,
            .uploading => .uploading,
            .rendering => if (job.state == .paused) .paused else .rendering,
            .downloading => .downloading,
            .done => .done,
            .failed => .failed,
        };
        if (job.state != state) {
            log.info("job {s}: {t} on {s}", .{ job.id, state, job.running_on.? });
            job.state = state;
            news.hub.queue_dirty = true;
        }
        const failed = errand.phase == .failed;
        if (failed) job.setError(news.hub.gpa, errand.error_text) catch |e| log.err("job {s}: {t}", .{ job.id, e });
        job_file.write(news.io, news.jobs_dir, news.hub.gpa, job.id, .{
            .state = state,
            .device = job.running_on.?,
            .moved = errand.moved(),
            .progress = if (errand.progress_length > 0) errand.progress[0..errand.progress_length] else null,
            .error_text = if (failed) errand.error_text else null,
            .log = if (failed) errand.log else null,
        });
    }
};

fn isPaired(hub: *const Hub, name: []const u8) bool {
    for (hub.devices.config.list, hub.devices.remotes) |entry, remote| {
        if (remote.paired and std.mem.eql(u8, entry.name, name)) return true;
    }
    return false;
}

fn isGone(hub: *const Hub, job: *Job, name: []const u8, now_ms: i64) bool {
    const grace_s = hub.devices.config.grace_s;
    if (!job.isOutOfReachFor(grace_s, now_ms)) return false;
    log.info("job {s}: {s} is out of reach for {d} s", .{ job.id, name, grace_s });
    return true;
}

/// The device is free, and one that is off can be left alone now.
fn end(hub: *Hub, link: *Link) void {
    link.endErrand();
    hub.devices_dirty = true;
    hub.list_changed = true;
}

/// Puts the job back in line at the front. One whose URL headers a restart lost can't be rendered again.
fn giveBack(hub: *Hub, index: usize) void {
    hub.queue.requeueFront(index);
    const job = &hub.queue.jobs.items[0];
    hub.queue_dirty = true;
    hub.devices_dirty = true;
    if (!job.lostHeaders()) return log.info("job {s}: back to the front", .{job.id});
    log.warn("job {s}: its headers are lost, it can't start again", .{job.id});
    job.state = .failed;
    job.setError(hub.gpa, Queue.headers_error) catch |e| log.err("job {s}: {t}", .{ job.id, e });
}
