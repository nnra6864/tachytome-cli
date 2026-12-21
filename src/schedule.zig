//! Which job `local` takes next, and which jobs no device can ever render. Only `local` has capabilities
//! until devices connect, so every other device in the list counts as not known yet.

const std = @import("std");
const Capabilities = @import("Capabilities.zig");
const constants = @import("constants.zig");
const Devices = @import("Devices.zig");
const fields = @import("fields.zig");
const Job = @import("Job.zig");
const log = @import("log.zig");
const Queue = @import("Queue.zig");
const test_util = @import("test_util.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// A job's `needs`: the encoder and features its `args` rely on.
pub const Needs = struct {
    encoder: ?[]const u8 = null,
    features: []const []const u8 = &.{},
};

/// What one device can do for one job.
pub const Fit = enum { meets, misses, unknown };

/// What a pass over the queue decided.
pub const Plan = struct {
    /// Index of the job `local` starts now.
    start: ?usize = null,
    /// True when jobs were failed, the queue changed.
    failed: bool = false,
};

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

/// One pass over the queue. Fails, with `error: "encoder"`, every waiting job that no device in the list can
/// render, on or off. Picks the first waiting job `local` can take when `can_start`: not held, not pinned
/// elsewhere, `needs` met, `local` on. No `devices` request yet means a list of just `local`, on.
pub fn plan(gpa: Allocator, q: *Queue, config: Devices.Config, local: Capabilities, can_start: bool) Allocator.Error!Plan {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var result: Plan = .{};
    for (q.jobs.items, 0..) |*job, i| {
        if (job.state != .waiting or job.held) continue;
        _ = arena.reset(.retain_capacity);
        switch (try judge(arena.allocator(), job, config, local)) {
            .wait => {},
            .fail => {
                log.warn("job {s}: no device can render it", .{job.id});
                try job.setError(gpa, constants.encoder_error);
                job.state = .failed;
                result.failed = true;
            },
            .local => if (can_start and result.start == null) {
                result.start = i;
            },
        }
    }
    return result;
}

const Verdict = enum { local, wait, fail };

fn judge(arena: Allocator, job: *const Job, config: Devices.Config, local: Capabilities) Allocator.Error!Verdict {
    const pinned = job.device;
    if (pinned) |name| {
        if (!isLocal(name)) return .wait;
    }
    const needs = parseNeeds(arena, job.needs) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidNeeds => {
            log.warn("job {s}: needs cannot be read", .{job.id});
            return .fail;
        },
    };
    const listed = config.list.len == 0 or hasLocal(config, false);
    if (!listed) return .wait;
    return switch (fit(local, needs)) {
        .unknown => .wait,
        .meets => if (config.list.len == 0 or hasLocal(config, true)) .local else .wait,
        .misses => if (pinned != null or onlyLocal(config)) .fail else .wait,
    };
}

fn isLocal(name: []const u8) bool {
    return std.mem.eql(u8, name, constants.local_device_name);
}

fn hasLocal(config: Devices.Config, must_be_on: bool) bool {
    for (config.list) |entry| {
        if (isLocal(entry.name) and (entry.on or !must_be_on)) return true;
    }
    return false;
}

fn onlyLocal(config: Devices.Config) bool {
    for (config.list) |entry| {
        if (!isLocal(entry.name)) return false;
    }
    return true;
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

const local_on = [_]Devices.Entry{.{ .name = "local", .address = "", .on = true }};
const local_off = [_]Devices.Entry{.{ .name = "local", .address = "", .on = false }};
const local_and_phone = [_]Devices.Entry{
    .{ .name = "local", .address = "", .on = true },
    .{ .name = "phone", .address = "p", .on = false },
};
const only_phone = [_]Devices.Entry{.{ .name = "phone", .address = "p", .on = true }};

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

test "local takes the first waiting job it can render, skipping held, pinned and running ones" {
    const gpa = std.testing.allocator;
    var caps = try testCaps(gpa);
    defer caps.deinit(gpa);
    var q: Queue = .{};
    defer q.deinit(gpa);
    try testJob(gpa, &q, "running", "");
    try testJob(gpa, &q, "held", "");
    try testJob(gpa, &q, "pinned", ",\"device\":\"phone\"");
    try testJob(gpa, &q, "av1", ",\"needs\":{\"encoder\":\"libsvtav1\"}");
    try testJob(gpa, &q, "ok", ",\"needs\":{\"encoder\":\"libx264\",\"features\":[\"setts\"]},\"device\":\"local\"");
    try testJob(gpa, &q, "later", "");
    q.jobs.items[0].state = .rendering;
    q.jobs.items[1].held = true;
    const result = try plan(gpa, &q, .{ .list = &local_and_phone }, caps, true);
    try std.testing.expectEqual(@as(?usize, 4), result.start);
    try std.testing.expect(!result.failed);
    try std.testing.expectEqual(Job.State.waiting, q.jobs.items[3].state);
}

test "nothing starts while local is busy, the queue is paused, local is off, or capabilities are unknown" {
    const gpa = std.testing.allocator;
    var caps = try testCaps(gpa);
    defer caps.deinit(gpa);
    var q: Queue = .{};
    defer q.deinit(gpa);
    try testJob(gpa, &q, "a", "");
    try std.testing.expectEqual(@as(?usize, 0), (try plan(gpa, &q, .{}, caps, true)).start);
    try std.testing.expectEqual(@as(?usize, 0), (try plan(gpa, &q, .{ .list = &local_on }, caps, true)).start);
    try std.testing.expectEqual(@as(?usize, null), (try plan(gpa, &q, .{}, caps, false)).start);
    try std.testing.expectEqual(@as(?usize, null), (try plan(gpa, &q, .{ .list = &local_off }, caps, true)).start);
    try std.testing.expectEqual(@as(?usize, null), (try plan(gpa, &q, .{ .list = &only_phone }, caps, true)).start);
    try std.testing.expectEqual(@as(?usize, null), (try plan(gpa, &q, .{}, .{}, true)).start);
    try std.testing.expectEqual(Job.State.waiting, q.jobs.items[0].state);
}

test "a job no device in the list can meet fails, also with local off" {
    const gpa = std.testing.allocator;
    var caps = try testCaps(gpa);
    defer caps.deinit(gpa);
    const configs = [_]Devices.Config{ .{}, .{ .list = &local_on }, .{ .list = &local_off } };
    for (configs) |config| {
        var q: Queue = .{};
        defer q.deinit(gpa);
        try testJob(gpa, &q, "av1", ",\"needs\":{\"encoder\":\"libsvtav1\"}");
        try testJob(gpa, &q, "ok", "");
        const result = try plan(gpa, &q, config, caps, false);
        try std.testing.expect(result.failed);
        try std.testing.expectEqual(Job.State.failed, q.jobs.items[0].state);
        try std.testing.expectEqualStrings(constants.encoder_error, q.jobs.items[0].error_text.?);
        try std.testing.expectEqual(Job.State.waiting, q.jobs.items[1].state);
    }
}

test "a job waits while another device might meet it or capabilities are unknown" {
    const gpa = std.testing.allocator;
    var caps = try testCaps(gpa);
    defer caps.deinit(gpa);
    var q: Queue = .{};
    defer q.deinit(gpa);
    try testJob(gpa, &q, "av1", ",\"needs\":{\"encoder\":\"libsvtav1\"}");
    try testJob(gpa, &q, "held", ",\"needs\":{\"encoder\":\"libsvtav1\"}");
    q.jobs.items[1].held = true;
    try std.testing.expect(!(try plan(gpa, &q, .{ .list = &local_and_phone }, caps, true)).failed);
    try std.testing.expect(!(try plan(gpa, &q, .{ .list = &only_phone }, caps, true)).failed);
    try std.testing.expect(!(try plan(gpa, &q, .{}, .{}, true)).failed);
    try std.testing.expect((try plan(gpa, &q, .{}, caps, true)).failed);
    try std.testing.expectEqual(Job.State.failed, q.jobs.items[0].state);
    try std.testing.expectEqual(Job.State.waiting, q.jobs.items[1].state);
}

test "a job pinned to local fails when local misses its needs, whatever else is listed" {
    const gpa = std.testing.allocator;
    var caps = try testCaps(gpa);
    defer caps.deinit(gpa);
    var q: Queue = .{};
    defer q.deinit(gpa);
    try testJob(gpa, &q, "a", ",\"needs\":{\"features\":[\"teleport\"]},\"device\":\"local\"");
    try testJob(gpa, &q, "b", ",\"needs\":{\"features\":[\"teleport\"]},\"device\":\"phone\"");
    try std.testing.expect((try plan(gpa, &q, .{ .list = &local_and_phone }, caps, true)).failed);
    try std.testing.expectEqual(Job.State.failed, q.jobs.items[0].state);
    try std.testing.expectEqual(Job.State.waiting, q.jobs.items[1].state);
}

test "a job whose needs cannot be read fails" {
    const gpa = std.testing.allocator;
    var q: Queue = .{};
    defer q.deinit(gpa);
    try testJob(gpa, &q, "a", ",\"needs\":{\"encoder\":[1]}");
    try std.testing.expect((try plan(gpa, &q, .{}, .{}, true)).failed);
    try std.testing.expectEqual(Job.State.failed, q.jobs.items[0].state);
}
