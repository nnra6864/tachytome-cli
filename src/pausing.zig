//! Pausing this machine, see "Pausing" in doc/DESIGN.md: it renders nothing until it's resumed, the jobs on
//! other devices go on.

const std = @import("std");
const constants = @import("constants.zig");
const Hub = @import("Hub.zig");
const log = @import("log.zig");

/// `when_done` lets the render that runs here finish, then it is `on`.
pub const Mode = enum { off, when_done, on };

/// Applies a request. The render of a client is frozen and goes on after `off`, the one of a host goes back to it.
pub fn set(hub: *Hub, mode: Mode) std.mem.Allocator.Error!void {
    // Nothing is left to wait for.
    if (hub.pause == mode or (hub.pause == .on and mode == .when_done)) return;
    switch (mode) {
        .on => try freeze(hub),
        .off => thaw(hub),
        .when_done => {},
    }
    change(hub, mode);
}

/// Call every tick, after the renders were followed: `when_done` becomes `on` once nothing renders here.
pub fn poll(hub: *Hub) void {
    if (hub.pause == .when_done and !hub.isRendering()) change(hub, .on);
}

fn change(hub: *Hub, mode: Mode) void {
    hub.pause = mode;
    hub.pause_dirty = true;
    hub.devices_dirty = true;
    if (hub.guests) |guests| guests.setPause(mode);
    log.info("{s}", .{switch (mode) {
        .off => "this machine is resumed",
        .when_done => "this machine is paused once its render is done",
        .on => "this machine is paused",
    }});
}

fn freeze(hub: *Hub) std.mem.Allocator.Error!void {
    const index = hub.queue.runningOn(constants.local_device_name) orelse return;
    const job = &hub.queue.jobs.items[index];
    if (job.isGuest()) {
        // Another machine of the farm can take it.
        _ = hub.queue.requeueFront(index);
        return;
    }
    // One the user paused stays paused later.
    if (job.state != .rendering) return;
    hub.setFrozen(try hub.gpa.dupe(u8, job.id));
    job.state = .paused;
    hub.queue_dirty = true;
}

fn thaw(hub: *Hub) void {
    const id = hub.frozen orelse return;
    defer hub.setFrozen(null);
    const job = &hub.queue.jobs.items[hub.queue.find(id) orelse return];
    if (job.state != .paused or !job.isOn(constants.local_device_name)) return;
    job.state = .rendering;
    hub.queue_dirty = true;
}

const test_util = @import("test_util.zig");
const Queue = @import("Queue.zig");

fn testHub(state: []const u8) !Hub {
    const gpa = std.testing.allocator;
    var hub = Hub.init(gpa, false);
    errdefer hub.deinit();
    const text = try std.fmt.allocPrint(gpa,
        \\{{"version":1,"jobs":[{{"id":"a","owner":1,"args":[],"input":{{"path":"p"}},"temp":"t","state":"{s}","running_on":"local"}}]}}
    , .{state});
    defer gpa.free(text);
    hub.queue = try Queue.parse(gpa, text);
    return hub;
}

test "a paused machine freezes its render, resuming goes on with it but not with one the user paused" {
    var hub = try testHub("rendering");
    defer hub.deinit();
    const job = &hub.queue.jobs.items[0];
    try set(&hub, .on);
    try std.testing.expectEqual(.paused, job.state);
    try std.testing.expect(hub.queue_dirty and hub.pause_dirty and hub.devices_dirty);
    try set(&hub, .when_done);
    try std.testing.expectEqual(.on, hub.pause);
    try set(&hub, .off);
    try std.testing.expectEqual(.rendering, job.state);

    job.state = .paused;
    try set(&hub, .on);
    try set(&hub, .off);
    try std.testing.expectEqual(.paused, job.state);
}

test "a render that left while the machine was paused stays as it is" {
    var hub = try testHub("rendering");
    defer hub.deinit();
    try set(&hub, .on);
    _ = hub.queue.requeueFront(0);
    try set(&hub, .off);
    try std.testing.expectEqual(.waiting, hub.queue.jobs.items[0].state);
    try set(&hub, .on);
    try std.testing.expect(hub.queue.cancel(hub.gpa, "a"));
    try set(&hub, .off);
}

test "paused when done waits for the render, and pausing right away still stops it" {
    var hub = try testHub("rendering");
    defer hub.deinit();
    const job = &hub.queue.jobs.items[0];
    try set(&hub, .when_done);
    poll(&hub);
    try std.testing.expectEqual(.when_done, hub.pause);
    try std.testing.expectEqual(.rendering, job.state);
    try set(&hub, .on);
    try std.testing.expectEqual(.paused, job.state);
    try set(&hub, .off);
    try set(&hub, .when_done);
    job.state = .done;
    poll(&hub);
    try std.testing.expectEqual(.on, hub.pause);
}
