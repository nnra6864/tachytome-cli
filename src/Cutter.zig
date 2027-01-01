//! Makes the cuts of jobs other devices take, with Tachytome's Lua, see "Cutting" in doc/DESIGN.md.
//! The queue says which ones: those `cutting` that need one. `Cuts` deletes them later.

const std = @import("std");
const Hub = @import("Hub.zig");
const Job = @import("Job.zig");
const log = @import("log.zig");
const Queue = @import("Queue.zig");
const recovery = @import("recovery.zig");
const Script = @import("Script.zig");

const Cutter = @This();
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// One that is being made.
const Cutting = struct {
    id: []u8,
    path: []u8,
    request: []u8,
    run: Script.Run = .{},

    fn destroy(c: *Cutting, gpa: Allocator) void {
        c.run.deinit(gpa);
        gpa.free(c.id);
        gpa.free(c.path);
        gpa.free(c.request);
        gpa.destroy(c);
    }
};

gpa: Allocator,
cuttings: std.ArrayList(*Cutting) = .empty,
last_number: u32 = 0,

/// Nothing to cut yet.
pub fn init(gpa: Allocator) Cutter {
    return .{ .gpa = gpa };
}

/// Stops what runs. What it wrote so far is deleted by the next daemon.
pub fn deinit(cutter: *Cutter) void {
    for (cutter.cuttings.items) |c| c.run.requestStop();
    for (cutter.cuttings.items) |c| c.destroy(cutter.gpa);
    cutter.cuttings.deinit(cutter.gpa);
    cutter.* = undefined;
}

/// Starts the cuts jobs need, hands in those that are done and stops those no job waits for. Call every tick.
pub fn poll(cutter: *Cutter, io: Io, hub: *Hub) void {
    var i = cutter.cuttings.items.len;
    while (i > 0) {
        i -= 1;
        const c = cutter.cuttings.items[i];
        const is_wanted = hub.queue.waitsForCut(c.id, c.path);
        if (!is_wanted) c.run.requestStop();
        if (!c.run.isDone()) continue;
        if (is_wanted) cutter.handIn(hub, c) else recovery.deleteFile(io, c.path);
        _ = cutter.cuttings.swapRemove(i);
        c.destroy(cutter.gpa);
    }
    for (hub.queue.jobs.items) |*job| {
        if (job.state != .cutting or !job.needsCut() or job.cut != null) continue;
        cutter.start(io, job) catch |e| {
            log.warn("job {s}: cannot make its cut: {t}", .{ job.id, e });
            job.refuseCut();
        };
        hub.queue_dirty = true;
    }
}

fn start(cutter: *Cutter, io: Io, job: *Job) !void {
    const gpa = cutter.gpa;
    try cutter.cuttings.ensureUnusedCapacity(gpa, 1);
    cutter.last_number += 1;
    const ext = Io.Dir.path.extension(job.temp);
    const base = try std.fmt.allocPrint(gpa, "{s}_cut{d}", .{ job.temp[0 .. job.temp.len - ext.len], cutter.last_number });
    defer gpa.free(base);
    const c = try gpa.create(Cutting);
    errdefer gpa.destroy(c);
    const id = try gpa.dupe(u8, job.id);
    errdefer gpa.free(id);
    const path = try std.fmt.allocPrint(gpa, "{s}{s}", .{ base, job.cut_ext.? });
    errdefer gpa.free(path);
    const request = try std.fmt.allocPrint(gpa, "{{\"type\":\"cut\",\"base\":{f},\"settings\":{s}}}", .{ std.json.fmt(base, .{}), job.settings.? });
    errdefer gpa.free(request);
    c.* = .{ .id = id, .path = path, .request = request };
    try job.startCut(gpa, path);
    errdefer job.cut = null;
    try c.run.start(gpa, io, request);
    cutter.cuttings.appendAssumeCapacity(c);
}

fn handIn(cutter: *Cutter, hub: *Hub, c: *const Cutting) void {
    hub.queue_dirty = true;
    const is_made = cutter.isMade(c) catch |e| blk: {
        log.warn("job {s}: its cut failed: {t}, sending the whole input", .{ c.id, e });
        break :blk false;
    };
    hub.queue.finishCut(c.id, is_made);
}

fn isMade(cutter: *const Cutter, c: *const Cutting) !bool {
    const Answer = struct { ok: bool, code: []const u8 = "", text: []const u8 = "" };
    const gpa = cutter.gpa;
    const answer = try std.json.parseFromSlice(Answer, gpa, try c.run.answer, .{ .ignore_unknown_fields = true });
    defer answer.deinit();
    if (!answer.value.ok) log.info("job {s}: its cut can't be made ({s} {s}), sending the whole input", .{ c.id, answer.value.code, std.mem.trimEnd(u8, answer.value.text, "\n") });
    return answer.value.ok;
}

const queue_text =
    \\{"version":1,"jobs":[{"id":"a","owner":7,"args":[],"input":{"path":"/nonexistent/a.mkv"},"temp":"/nonexistent/out.mp4",
    \\"settings":{"input_file":"/nonexistent/a.mkv","extract":{"format":"avi","start":0,"reads_from":0,"reads_to":1,"streams":[{"type":"video"}]}},
    \\"cut_ext":".mkv","state":"cutting","running_on":"phone"}]}
;

fn testHub() !Hub {
    var hub: Hub = Hub.init(std.testing.allocator, false);
    hub.queue.deinit(hub.gpa);
    hub.queue = try Queue.parse(hub.gpa, queue_text);
    return hub;
}

test "a cut that can't be made gives the job the whole input" {
    const io = std.testing.io;
    var hub = try testHub();
    defer hub.deinit();
    var cutter: Cutter = .init(std.testing.allocator);
    defer cutter.deinit();
    cutter.poll(io, &hub);
    const job = &hub.queue.jobs.items[0];
    try std.testing.expectEqualStrings("/nonexistent/out_cut1.mkv", job.cut.?.path);
    try std.testing.expect(job.needsCut() and hub.queue_dirty);
    while (cutter.cuttings.items.len > 0) {
        cutter.poll(io, &hub);
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    try std.testing.expect(!job.needsCut() and job.cut == null);
}

test "a cut whose job is gone is stopped and changes nothing" {
    const io = std.testing.io;
    var hub = try testHub();
    defer hub.deinit();
    var cutter: Cutter = .init(std.testing.allocator);
    defer cutter.deinit();
    cutter.poll(io, &hub);
    try std.testing.expect(hub.queue.cancel(hub.gpa, "a"));
    while (cutter.cuttings.items.len > 0) {
        cutter.poll(io, &hub);
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    try std.testing.expect(hub.queue.isEmpty());
}
