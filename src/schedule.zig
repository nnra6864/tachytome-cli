//! Which job goes to which device next, and which jobs no device can ever render, see "Scheduling" in
//! doc/DESIGN.md. Until a device's capabilities are known it might be able to render anything.

const std = @import("std");
const Capabilities = @import("Capabilities.zig");
const constants = @import("constants.zig");
const fields = @import("fields.zig");
const Job = @import("Job.zig");
const log = @import("log.zig");
const portable = @import("portable.zig");
const Queue = @import("Queue.zig");
const test_util = @import("test_util.zig");
const wire = @import("wire.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// A job's `needs`.
pub const Needs = wire.Needs;

/// What one device can do for one job.
pub const Fit = enum { meets, misses, unknown };

/// Reads the `needs` JSON text of a job, null is no needs. Strings point into `arena`.
pub fn parseNeeds(arena: Allocator, raw: ?[]const u8) (Allocator.Error || error{InvalidNeeds})!Needs {
    const text = raw orelse return .{};
    const value = std.json.parseFromSliceLeaky(Value, arena, text, fields.parse_options) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidNeeds,
    };
    if (value == .null) return .{};
    if (value != .object) return error.InvalidNeeds;
    var diag: fields.Diagnostic = .{};
    const encoder = fields.optionalString(value.object, "encoder", &diag) catch return error.InvalidNeeds;
    const list = fields.optional(value.object, "features") orelse return .{ .encoder = encoder };
    if (list != .array) return error.InvalidNeeds;
    const features = try arena.alloc([]const u8, list.array.items.len);
    for (list.array.items, features) |item, *slot| {
        if (item != .string) return error.InvalidNeeds;
        slot.* = item.string;
    }
    return .{ .encoder = encoder, .features = features };
}

/// Whether capabilities `caps` meet `needs`, unknown while nothing was probed.
pub fn fit(caps: Capabilities, needs: Needs) Fit {
    if (caps.ffmpeg == null) return .unknown;
    if (needs.encoder) |encoder| {
        if (!contains(caps.encoders, encoder)) return .misses;
    }
    for (needs.features) |feature| {
        if (!contains(caps.features, feature)) return .misses;
    }
    return .meets;
}

/// One device a pass can hand jobs to.
pub const Slot = struct {
    name: []const u8,
    caps: Capabilities,
    /// Turned on and paired.
    on: bool = true,
    /// How many jobs it can take right now.
    room: usize = 1,
    is_unreachable: bool = false,
    /// It would hand a host's job on to others.
    is_farm: bool = false,
    /// What it can do for hosts if that isn't `caps`.
    guest_caps: ?Capabilities = null,

    fn isLocal(slot: Slot) bool {
        return std.mem.eql(u8, slot.name, constants.local_device_name);
    }
};

/// A pass over the queue: job `job` starts on slot `slot`.
pub const Start = struct { slot: usize, job: usize };

/// What a pass decided.
pub const Plan = struct {
    starts: []const Start,
    /// True when jobs were failed, the queue changed.
    failed: bool,
};

/// One pass over the queue. Fails every waiting job no slot can ever render, and those only unreachable ones
/// could for `grace_s`. Then every slot, in order, takes as many as it has room for of the first waiting jobs it can render that aren't
/// held, pinned elsewhere or blocked by an earlier one. A paused queue only keeps this machine's own jobs back. `list_known` is false until Tachytome sent its
/// devices, a pinned job waits for that. The starts live in `arena`.
pub fn plan(arena: Allocator, gpa: Allocator, q: *Queue, slots: []const Slot, list_known: bool, grace_s: u32, now_ms: i64) Allocator.Error!Plan {
    var starts: std.ArrayList(Start) = .empty;
    var failed = false;
    var waiting: std.ArrayList(Candidate) = .empty;
    for (q.jobs.items, 0..) |*job, i| {
        if (job.state != .waiting or job.held_by != null) continue;
        if (q.isBlocked(i)) {
            // It waits for a job, not for a device.
            job.out_of_reach_ms = null;
            continue;
        }
        if (!list_known and job.device != null and !isLocal(job.device.?)) continue;
        const needs: ?Needs = parseNeeds(arena, job.needs) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidNeeds => null,
        };
        const candidate: Candidate = .{ .index = i, .job = job, .needs = needs orelse .{}, .is_portable = wire.validId(job.id) and portable.check(job.args) };
        const error_text = if (needs == null) constants.encoder_error else judge(candidate, slots, q.paused and !job.isGuest(), grace_s, now_ms) orelse {
            if (!q.paused or job.isGuest()) try waiting.append(arena, candidate);
            continue;
        };
        log.warn("job {s}: no device can render it, {s}", .{ job.id, error_text });
        try job.setError(gpa, error_text);
        job.state = .failed;
        job.out_of_reach_ms = null;
        failed = true;
    }
    for (slots, 0..) |slot, slot_index| {
        if (!slot.on) continue;
        var room = slot.room;
        var i: usize = 0;
        while (room > 0 and i < waiting.items.len) {
            const candidate = waiting.items[i];
            if (candidate.fitOn(slot) != .meets) {
                i += 1;
                continue;
            }
            try starts.append(arena, .{ .slot = slot_index, .job = candidate.index });
            _ = waiting.orderedRemove(i);
            room -= 1;
        }
    }
    return .{ .starts = starts.items, .failed = failed };
}

/// Whether a waiting job is there that isn't held.
pub fn anyWaiting(q: *const Queue) bool {
    for (q.jobs.items) |job| {
        if (job.state == .waiting and job.held_by == null) return true;
    }
    return false;
}

const Candidate = struct {
    index: usize,
    job: *Job,
    needs: Needs,
    is_portable: bool,

    fn isFor(c: Candidate, slot: Slot) bool {
        return if (c.job.device) |pinned| std.mem.eql(u8, pinned, slot.name) else true;
    }

    fn fitOn(c: Candidate, slot: Slot) Fit {
        if (!c.isFor(slot) or !(slot.isLocal() or c.is_portable)) return .misses;
        const host = c.job.guest_of orelse return fit(slot.caps, c.needs);
        // Not back to where it came from, and not through a second farm, which could send it in circles.
        if (slot.is_farm or std.mem.eql(u8, slot.name, host)) return .misses;
        return fit(slot.guest_caps orelse slot.caps, c.needs);
    }
};

/// The `error` of a job that can't go anywhere, null while it can wait.
fn judge(c: Candidate, slots: []const Slot, paused: bool, grace_s: u32, now_ms: i64) ?[]const u8 {
    var any = false;
    var only_args = false;
    var in_reach = false;
    var out_of_reach = false;
    for (slots) |slot| {
        if (c.fitOn(slot) == .misses) {
            only_args = only_args or (!c.is_portable and c.isFor(slot) and !slot.isLocal() and fit(slot.caps, c.needs) != .misses);
            continue;
        }
        any = true;
        if (!slot.on) continue;
        if (slot.is_unreachable) out_of_reach = true else in_reach = true;
    }
    if (!any) return if (only_args) constants.args_error else constants.encoder_error;
    // A paused queue waits for the user, not for a device.
    if (paused or in_reach or !out_of_reach) {
        c.job.out_of_reach_ms = null;
        return null;
    }
    return if (c.job.isOutOfReachFor(grace_s, now_ms)) constants.unreachable_error else null;
}

fn isLocal(name: []const u8) bool {
    return std.mem.eql(u8, name, constants.local_device_name);
}

fn contains(list: []const []const u8, name: []const u8) bool {
    for (list) |entry| {
        if (std.mem.eql(u8, entry, name)) return true;
    }
    return false;
}

fn testCaps(gpa: Allocator) !Capabilities {
    return Capabilities.build(gpa, .{
        .version = "ffmpeg version 7.1.1 Copyright\n",
        .encoders = "Encoders:\n ------\n V....D libx264  x\n A....D aac  y\n",
        .bsfs = "Bitstream filters:\nsetts\n",
    }, test_util.AllowHardware{});
}

fn testJob(gpa: Allocator, q: *Queue, id: []const u8, extra: []const u8) !void {
    const text = try std.fmt.allocPrint(gpa, "{{\"id\":\"{s}\",\"owner\":1,\"args\":[\"ffmpeg\"],\"input\":{{\"path\":\"p\"}},\"temp\":\"t\"{s}}}", .{ id, extra });
    defer gpa.free(text);
    var job = try test_util.job(gpa, text);
    defer job.deinit(gpa);
    _ = try q.submit(gpa, &job, null);
}

test "needs are read from their JSON text, missing parts need nothing" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const full = try parseNeeds(a, "{\"encoder\":\"libx264\",\"features\":[\"setts\"]}");
    try std.testing.expectEqualStrings("libx264", full.encoder.?);
    try std.testing.expectEqualStrings("setts", full.features[0]);
    const none = try parseNeeds(a, null);
    try std.testing.expectEqual(@as(?[]const u8, null), none.encoder);
    try std.testing.expectEqual(@as(usize, 0), (try parseNeeds(a, "{}")).features.len);
    try std.testing.expectEqual(@as(?[]const u8, null), (try parseNeeds(a, "null")).encoder);
    try std.testing.expectError(error.InvalidNeeds, parseNeeds(a, "[1]"));
    try std.testing.expectError(error.InvalidNeeds, parseNeeds(a, "{\"encoder\":5}"));
    try std.testing.expectError(error.InvalidNeeds, parseNeeds(a, "{\"features\":\"setts\"}"));
    try std.testing.expectError(error.InvalidNeeds, parseNeeds(a, "{\"features\":[1]}"));
}

test "capabilities meet needs only with the encoder and every feature" {
    const gpa = std.testing.allocator;
    var caps = try testCaps(gpa);
    defer caps.deinit(gpa);
    try std.testing.expectEqual(Fit.meets, fit(caps, .{}));
    try std.testing.expectEqual(Fit.meets, fit(caps, .{ .encoder = "libx264", .features = &.{"setts"} }));
    try std.testing.expectEqual(Fit.misses, fit(caps, .{ .encoder = "libsvtav1" }));
    try std.testing.expectEqual(Fit.misses, fit(caps, .{ .features = &.{ "setts", "teleport" } }));
    try std.testing.expectEqual(Fit.unknown, fit(.{}, .{}));
}

/// A queue, one device with every test capability and the passes over them.
const TestQueue = struct {
    q: Queue = .{},
    caps: Capabilities,
    arena: std.heap.ArenaAllocator,

    fn init() !TestQueue {
        return .{ .caps = try testCaps(std.testing.allocator), .arena = .init(std.testing.allocator) };
    }

    fn deinit(t: *TestQueue) void {
        t.q.deinit(std.testing.allocator);
        t.caps.deinit(std.testing.allocator);
        t.arena.deinit();
    }

    fn add(t: *TestQueue, id: []const u8, extra: []const u8) !void {
        try testJob(std.testing.allocator, &t.q, id, extra);
    }

    fn local(t: *const TestQueue) Slot {
        return .{ .name = "local", .caps = t.caps };
    }

    fn phone(t: *const TestQueue) Slot {
        return .{ .name = "phone", .caps = t.caps };
    }

    fn pass(t: *TestQueue, slots: []const Slot, now_ms: i64) !Plan {
        return plan(t.arena.allocator(), std.testing.allocator, &t.q, slots, true, 60, now_ms);
    }

    fn expectStarts(t: *TestQueue, slots: []const Slot, expected: []const Start) !void {
        try std.testing.expectEqualSlices(Start, expected, (try t.pass(slots, 0)).starts);
    }

    fn expectFailed(t: *TestQueue, slots: []const Slot, error_text: []const u8) !void {
        try std.testing.expect((try t.pass(slots, 0)).failed);
        try std.testing.expectEqual(Job.State.failed, t.q.jobs.items[0].state);
        try std.testing.expectEqualStrings(error_text, t.q.jobs.items[0].error_text.?);
    }
};

const needs_av1 = ",\"needs\":{\"encoder\":\"libsvtav1\"}";

test "a slot takes the first waiting job it can render, skipping held, pinned and running ones" {
    var t = try TestQueue.init();
    defer t.deinit();
    try t.add("running", "");
    try t.add("held", "");
    try t.add("pinned", ",\"device\":\"phone\"");
    try t.add("av1", needs_av1);
    try t.add("ok", ",\"needs\":{\"encoder\":\"libx264\",\"features\":[\"setts\"]},\"device\":\"local\"");
    try t.add("later", "");
    t.q.jobs.items[0].state = .rendering;
    t.q.jobs.items[1].held_by = 1;
    const unknown: Slot = .{ .name = "phone", .caps = .{} };
    try t.expectStarts(&.{ t.local(), unknown }, &.{.{ .slot = 0, .job = 4 }});
    try std.testing.expectEqual(Job.State.waiting, t.q.jobs.items[3].state);
}

test "a job waits for the ones before it that share a file with it, the others go on" {
    var t = try TestQueue.init();
    defer t.deinit();
    try t.add("a", ",\"reads\":\"/clip\",\"writes\":\"/a\"");
    try t.add("b", ",\"reads\":\"/b\",\"writes\":\"/clip\"");
    try t.add("c", ",\"reads\":\"/clip\",\"writes\":\"/c\"");
    try t.add("d", ",\"reads\":\"/b\",\"writes\":\"/d\"");
    try t.add("e", ",\"reads\":\"/e\",\"writes\":\"/d\"");
    const slots = [_]Slot{ t.local(), t.phone(), t.local(), t.local() };
    const jobs = t.q.jobs.items;
    try t.expectStarts(&slots, &.{ .{ .slot = 0, .job = 0 }, .{ .slot = 1, .job = 3 } });
    for ([_]Job.State{ .rendering, .downloading, .done }) |state| {
        jobs[0].state = state;
        try t.expectStarts(&slots, &.{.{ .slot = 0, .job = 3 }});
    }
    jobs[0].state = .waiting;
    jobs[0].held_by = 1;
    try t.expectStarts(&slots, &.{.{ .slot = 0, .job = 3 }});
    jobs[0].state = .failed;
    try t.expectStarts(&slots, &.{ .{ .slot = 0, .job = 1 }, .{ .slot = 1, .job = 3 } });
}

test "a job that waits for another one doesn't run out of time to reach a device" {
    var t = try TestQueue.init();
    defer t.deinit();
    try t.add("a", ",\"reads\":\"/clip\"");
    try t.add("b", ",\"writes\":\"/clip\"");
    t.q.jobs.items[0].state = .rendering;
    var away = t.phone();
    away.is_unreachable = true;
    away.room = 0;
    try std.testing.expect(!(try t.pass(&.{away}, 1000)).failed);
    try std.testing.expect(!(try t.pass(&.{away}, 200_000)).failed);
    t.q.jobs.items[0].state = .failed;
    try std.testing.expect(!(try t.pass(&.{away}, 200_000)).failed);
}

test "free slots take jobs in list order, busy ones are skipped, and no job goes twice" {
    var t = try TestQueue.init();
    defer t.deinit();
    try t.add("a", "");
    try t.add("b", "");
    try t.expectStarts(&.{ t.phone(), t.local() }, &.{ .{ .slot = 0, .job = 0 }, .{ .slot = 1, .job = 1 } });
    var busy = t.phone();
    busy.room = 0;
    try t.expectStarts(&.{ busy, t.local() }, &.{.{ .slot = 1, .job = 0 }});
    try t.expectStarts(&.{ busy, t.local(), t.local() }, &.{ .{ .slot = 1, .job = 0 }, .{ .slot = 2, .job = 1 } });
}

test "a slot with room takes several, and a paused queue still renders for hosts" {
    var t = try TestQueue.init();
    defer t.deinit();
    for ([_][]const u8{ "a", "b", "c" }) |id| try t.add(id, "");
    var farm = t.phone();
    farm.room = 2;
    try t.expectStarts(&.{ farm, t.local() }, &.{ .{ .slot = 0, .job = 0 }, .{ .slot = 0, .job = 1 }, .{ .slot = 1, .job = 2 } });
    t.q.jobs.items[1].guest_of = "desk";
    _ = t.q.setPaused(true);
    try t.expectStarts(&.{farm}, &.{.{ .slot = 0, .job = 1 }});
}

test "a host's job goes neither back to it nor to another farm, and needs what the machine offers hosts" {
    var t = try TestQueue.init();
    defer t.deinit();
    try t.add("a", "");
    t.q.jobs.items[0].guest_of = "phone";
    var farm: Slot = .{ .name = "farm", .caps = t.caps, .is_farm = true };
    try t.expectStarts(&.{ t.phone(), farm, t.local() }, &.{.{ .slot = 2, .job = 0 }});
    farm.is_farm = false;
    try t.expectStarts(&.{ t.phone(), farm, t.local() }, &.{.{ .slot = 1, .job = 0 }});
    var here = t.local();
    here.guest_caps = .{};
    try t.expectStarts(&.{here}, &.{});
}

test "nothing starts while the slot is busy, the queue is paused, the slot is off, or capabilities are unknown" {
    var t = try TestQueue.init();
    defer t.deinit();
    try t.add("a", "");
    var busy = t.local();
    busy.room = 0;
    var off = t.local();
    off.on = false;
    try t.expectStarts(&.{busy}, &.{});
    try t.expectStarts(&.{off}, &.{});
    try t.expectStarts(&.{.{ .name = "local", .caps = .{} }}, &.{});
    t.q.paused = true;
    try t.expectStarts(&.{t.local()}, &.{});
    t.q.paused = false;
    try std.testing.expectEqual(Job.State.waiting, t.q.jobs.items[0].state);
    try t.expectStarts(&.{t.local()}, &.{.{ .slot = 0, .job = 0 }});
}

test "a job no device can meet fails, also with the device off or the queue paused" {
    for ([_]bool{ true, false }) |on| {
        var t = try TestQueue.init();
        defer t.deinit();
        try t.add("av1", needs_av1);
        try t.add("ok", "");
        t.q.paused = true;
        var slot = t.local();
        slot.on = on;
        try t.expectFailed(&.{slot}, constants.encoder_error);
        try std.testing.expectEqual(Job.State.waiting, t.q.jobs.items[1].state);
    }
}

test "a job waits while a device that is off or not known yet might meet it, a held one always" {
    var t = try TestQueue.init();
    defer t.deinit();
    try t.add("held", needs_av1);
    t.q.jobs.items[0].held_by = 1;
    try t.add("av1", needs_av1);
    const unknown: Slot = .{ .name = "phone", .caps = .{}, .on = false };
    try std.testing.expect(!(try t.pass(&.{ t.local(), unknown }, 0)).failed);
    try std.testing.expect(!(try t.pass(&.{ t.local(), unknown }, 1_000_000)).failed);
    try std.testing.expect((try t.pass(&.{t.local()}, 0)).failed);
    try std.testing.expectEqual(Job.State.waiting, t.q.jobs.items[0].state);
}

test "a pinned job fails when its device misses its needs or isn't listed, but not before the list is known" {
    var t = try TestQueue.init();
    defer t.deinit();
    try t.add("a", needs_av1 ++ ",\"device\":\"local\"");
    try t.expectFailed(&.{ t.local(), .{ .name = "phone", .caps = .{} } }, constants.encoder_error);
    try t.add("b", ",\"device\":\"phone\"");
    const early = try plan(t.arena.allocator(), std.testing.allocator, &t.q, &.{t.local()}, false, 60, 0);
    try std.testing.expect(!early.failed);
    try std.testing.expect((try t.pass(&.{t.local()}, 0)).failed);
}

test "a job only unreachable devices meet fails after the grace, which a paused queue stops" {
    var t = try TestQueue.init();
    defer t.deinit();
    try t.add("a", "");
    var away = t.phone();
    away.room = 0;
    away.is_unreachable = true;
    try std.testing.expect(!(try t.pass(&.{away}, 1000)).failed);
    try std.testing.expect(!(try t.pass(&.{away}, 60_999)).failed);
    t.q.paused = true;
    try std.testing.expect(!(try t.pass(&.{away}, 61_000)).failed);
    t.q.paused = false;
    try std.testing.expect(!(try t.pass(&.{away}, 61_000)).failed);
    try std.testing.expect((try t.pass(&.{away}, 121_000)).failed);
    try std.testing.expectEqualStrings(constants.unreachable_error, t.q.jobs.items[0].error_text.?);
}

test "a job that names other files stays on this machine" {
    const gpa = std.testing.allocator;
    var t = try TestQueue.init();
    defer t.deinit();
    var job = try test_util.job(gpa,
        \\{"id":"a","owner":1,"args":["ffmpeg","-vf","subtitles=/a.ass"],"input":{"path":"p"},"temp":"t"}
    );
    defer job.deinit(gpa);
    _ = try t.q.submit(gpa, &job, null);
    try t.expectStarts(&.{ t.phone(), t.local() }, &.{.{ .slot = 1, .job = 0 }});
    try t.expectFailed(&.{t.phone()}, constants.args_error);
}

test "a job whose needs cannot be read fails" {
    var t = try TestQueue.init();
    defer t.deinit();
    try t.add("a", ",\"needs\":{\"encoder\":[1]}");
    try t.expectFailed(&.{t.local()}, constants.encoder_error);
}
