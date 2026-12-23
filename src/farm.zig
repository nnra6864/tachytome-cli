//! A farm hands the jobs of its hosts on to the devices in its list, see "Farms" in doc/DESIGN.md. Such a job is
//! both a `Guest`, which talks to the host, and one in the queue, which finds it a machine like any other. This
//! keeps the two together.

const std = @import("std");
const constants = @import("constants.zig");
const Guest = @import("Guest.zig");
const Guests = @import("Guests.zig");
const Hub = @import("Hub.zig");
const Job = @import("Job.zig");
const Links = @import("Links.zig");
const Machine = @import("Machine.zig");
const Local = @import("Local.zig");
const Queue = @import("Queue.zig");
const log = @import("log.zig");
const recovery = @import("recovery.zig");
const wire = @import("wire.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Call every tick, after the renders were followed and before jobs are handed out. Also when this is no farm,
/// one that was turned off has jobs to take back. `own_id` is this install's, in hex.
pub fn poll(io: Io, hub: *Hub, local: *const Local, links: ?*Links, own_id: []const u8) void {
    const guests = hub.guests orelse return;
    var arena: std.heap.ArenaAllocator = .init(hub.gpa);
    defer arena.deinit();
    measure(arena.allocator(), hub, guests, own_id) catch |e| return log.err("cannot run the farm: {t}", .{e});
    guests.lock();
    defer guests.unlock();
    for (guests.list.items) |guest| {
        if (guest.farmed) {
            follow(io, hub, guests, guest, local, links);
        } else if (hub.farm and guest.state == .ready and guest.render == null and !guest.dropping and !guest.returning) {
            enqueue(arena.allocator(), io, hub, guest) catch |e| switch (e) {
                // This machine has it in its own queue, it became a farm meanwhile. Or only the host still knows its headers.
                error.AlreadyQueued, error.HeadersLost => guests.giveBack(guest),
                else => {
                    log.warn("job {s}: cannot queue it: {t}", .{ guest.offer.id, e });
                    guests.failed(guest, constants.transfer_error, "the farm cannot queue it");
                },
            };
        }
    }
}

/// A machine of the farm, and whether it could take a host's job now or has one.
const Spot = struct {
    machine: Machine,
    is_open: bool,
    /// Another one that is connected and not paused.
    is_reachable: bool = false,
};

/// Every machine that renders for hosts: this one if it should, and the ones that are on, with those behind
/// another farm. Lives in `arena` and `hub`.
fn survey(arena: Allocator, hub: *const Hub, own_id: []const u8) Allocator.Error![]const Spot {
    const q = &hub.queue;
    var spots: std.ArrayList(Spot) = .empty;
    if (hub.options.farm_renders) {
        const can_render = hub.pause == .off and !(if (hub.guests) |guests| guests.isBusy() else false);
        try add(arena, &spots, .{
            .machine = .{ .id = own_id, .free = can_render and q.runningOn(constants.local_device_name) == null, .caps = hub.devices.offered() },
            .is_open = can_render and q.ownOn(constants.local_device_name) == null,
        });
    }
    for (hub.devices.config.list, hub.devices.remotes) |entry, *remote| {
        if (!entry.on or isLocal(entry.name) or !remote.paired or remote.state == .unpaired) continue;
        const is_here = remote.state == .idle or remote.state == .busy;
        const machines = remote.profile.machines orelse {
            const is_free = remote.state == .idle and q.runningOn(entry.name) == null;
            try add(arena, &spots, .{
                .machine = .{ .id = remote.profile.id, .free = is_free, .caps = remote.caps },
                .is_open = is_free or (is_here and q.guestsOn(entry.name) > 0),
                .is_reachable = is_here,
            });
            continue;
        };
        var room = if (is_here) remote.slots -| q.countOn(entry.name) else 0;
        var ours = if (is_here) q.guestsOn(entry.name) else 0;
        for (machines) |machine| {
            // What it gets to through this farm is counted here.
            if (machine.goesThrough(own_id) or machine.is(own_id)) continue;
            var next = machine;
            next.via = try std.mem.concat(arena, []const u8, &.{ &.{remote.profile.id}, machine.via });
            next.free = machine.free and room > 0;
            room -|= @intFromBool(next.free);
            // Which of them has our jobs it doesn't say, how many is enough.
            const is_ours = !next.free and ours > 0;
            ours -|= @intFromBool(is_ours);
            try add(arena, &spots, .{ .machine = next, .is_open = next.free or is_ours, .is_reachable = is_here });
        }
    }
    return spots.items;
}

/// Adds `spot`, one that is there already counts only once, with the shorter way.
fn add(arena: Allocator, spots: *std.ArrayList(Spot), spot: Spot) Allocator.Error!void {
    for (spots.items) |*known| {
        if (!known.machine.is(spot.machine.id)) continue;
        if (spot.machine.via.len < known.machine.via.len) known.* = spot;
        return;
    }
    try spots.append(arena, spot);
}

/// The machines hosts hear about, null when this is no farm. Lives in `arena` and `hub`.
pub fn machinesOf(arena: Allocator, hub: *const Hub, own_id: []const u8) Allocator.Error!?[]const Machine {
    if (!hub.farm) return null;
    const spots = try survey(arena, hub, own_id);
    const machines = try arena.alloc(Machine, spots.len);
    for (spots, machines) |spot, *machine| machine.* = spot.machine;
    return machines;
}

/// Tells `guests` how much room there is.
fn measure(arena: Allocator, hub: *Hub, guests: *Guests, own_id: []const u8) Allocator.Error!void {
    if (!hub.farm) return guests.setFarm(null);
    var open: std.ArrayList(Guests.Farm.Spot) = .empty;
    var has_others = false;
    for (try survey(arena, hub, own_id)) |spot| {
        has_others = has_others or spot.is_reachable;
        if (spot.is_open) try open.append(arena, .{ .via = spot.machine.via });
    }
    // Pausing a farm that doesn't render, or reaches nobody else, stops all it could do for its hosts.
    const is_paused = hub.queue.paused or (hub.pause != .off and !(hub.options.farm_renders and has_others));
    try guests.setFarm(.{ .machines = open.items, .is_paused = is_paused });
}

fn enqueue(arena: Allocator, io: Io, hub: *Hub, guest: *Guest) !void {
    const offer = &guest.offer;
    const lost_headers = guest.had_headers and offer.headers.len == 0;
    if (lost_headers and guest.on == null) return error.HeadersLost;
    // Left by a render that a restart interrupted, ffmpeg would ask before writing over it.
    recovery.deleteFile(io, guest.output);
    const job: Job = .{
        .id = offer.id,
        .owner = 0,
        .args = offer.args,
        .input = if (offer.url) |url| .{ .url = .{ .url = url, .headers = offer.headers, .had_headers = guest.had_headers } } else .{ .path = guest.input },
        .temp = guest.output,
        .needs = try wire.render(arena, offer.needs),
        .device = null,
        .settings = null,
        .guest_of = guest.host,
        .via = offer.via,
    };
    if (!try hub.queue.submit(hub.gpa, &job, null)) return error.AlreadyQueued;
    guest.farmed = true;
    const device = guest.on orelse return;
    // It got it before this farm restarted, `errands` asks whether it still has it.
    const queued = &hub.queue.jobs.items[hub.queue.find(offer.id).?];
    try queued.setRunningOn(hub.gpa, device);
    queued.state = .rendering;
}

/// Tells the guest what became of its job, and the job what the host wants.
fn follow(io: Io, hub: *Hub, guests: *Guests, guest: *Guest, local: *const Local, links: ?*Links) void {
    const id = guest.offer.id;
    const is_wanted = hub.farm and guest.isActive() and !guest.dropping;
    if (hub.queue.find(id)) |index| {
        if (is_wanted) followJob(io, hub, guests, guest, &hub.queue.jobs.items[index]);
        if (is_wanted and guest.isActive()) return;
        // Whoever renders it sees that next.
        _ = hub.queue.cancel(hub.gpa, id);
        hub.devices_dirty = true;
    }
    if (isInUse(id, local, links)) return;
    guest.farmed = false;
    _ = guest.setOn(hub.gpa, null) catch unreachable; // only a name needs memory
    if (guest.isActive() and guest.state == .rendering) guest.state = .ready;
}

fn followJob(io: Io, hub: *Hub, guests: *Guests, guest: *Guest, job: *Job) void {
    const device = if (job.isUnderway() and !job.isOn(constants.local_device_name)) job.running_on else null;
    if (guest.setOn(hub.gpa, device) catch false) guests.save(guest);
    switch (job.state) {
        .waiting, .cutting, .uploading => {
            if (guest.state == .rendering) enter(guests, guest, .ready, null);
            if (job.state == .waiting and guests.farm.?.is_paused) guests.giveBack(guest);
        },
        .rendering, .paused, .downloading => {
            if (guest.state != .rendering or guest.pid != job.pid) enter(guests, guest, .rendering, job.pid);
            if (job.state == .downloading or (job.state == .paused) == guest.want_paused) return;
            job.state = if (guest.want_paused) .paused else .rendering;
            hub.devices_dirty = true;
            log.info("job {s} of {s}: {s}", .{ guest.offer.id, guest.host, if (guest.want_paused) "paused" else "resumed" });
            guests.changed(guest);
        },
        .done => {
            const info = Io.Dir.cwd().statFile(io, guest.output, .{}) catch |e| {
                log.warn("job {s}: its output is gone: {t}", .{ guest.offer.id, e });
                return guests.failed(guest, constants.transfer_error, "the farm lost the output");
            };
            guest.pid = null;
            guests.done(guest, info.size);
            guests.finished(guest, Io.Clock.real.now(io).toSeconds());
        },
        .failed => {
            const reason = job.error_text orelse constants.ffmpeg_error;
            // The host may know a machine that can be reached, and still has the headers a restart lost.
            if (std.mem.eql(u8, reason, constants.unreachable_error) or std.mem.eql(u8, reason, Queue.headers_error)) return guests.giveBack(guest);
            if (guests.farm.?.machines.len == 0) return guests.giveBack(guest);
            guests.failed(guest, reason, "no machine of the farm can render it");
        },
    }
}

fn enter(guests: *Guests, guest: *Guest, state: Guest.State, pid: ?u32) void {
    guest.state = state;
    guest.pid = pid;
    if (state == .ready) guest.progress_length = 0;
    guests.save(guest);
    guests.changed(guest);
}

/// Whether some machine may still read the input or write the output.
fn isInUse(id: []const u8, local: *const Local, links: ?*Links) bool {
    if (local.has(id)) return true;
    const all = links orelse return false;
    for (all.list.items) |link| if (link.hasErrand(id)) return true;
    return false;
}

fn isLocal(name: []const u8) bool {
    return std.mem.eql(u8, name, constants.local_device_name);
}

/// A farm without connections, `phone` is a paired device.
const TestFarm = struct {
    tmp: std.testing.TmpDir,
    guests: Guests,
    hub: Hub,
    local: Local,

    fn init(f: *TestFarm) !void {
        const gpa = std.testing.allocator;
        f.tmp = std.testing.tmpDir(.{});
        f.guests = try .init(gpa, std.testing.io, f.tmp.dir);
        f.hub = Hub.init(gpa, false);
        f.local = Local.init(gpa);
        f.hub.guests = &f.guests;
        f.hub.setFarm(true);
        f.hub.options.farm_renders = true;
        _ = try f.hub.devices.set(gpa, .{ .list = &.{
            .{ .name = "phone", .addresses = &.{"p"}, .on = true },
            .{ .name = constants.local_device_name, .addresses = &.{}, .on = true },
        } });
        f.hub.devices.remotes[0].paired = true;
        f.hub.devices.remotes[0].state = .idle;
    }

    fn deinit(f: *TestFarm) void {
        f.local.deinit();
        f.hub.deinit();
        f.guests.stop();
        f.guests.deinit();
        f.tmp.cleanup();
    }

    fn tick(f: *TestFarm) void {
        poll(std.testing.io, &f.hub, &f.local, null, "me");
        _ = f.guests.poll(0, 0);
    }

    fn offer(f: *TestFarm, id: []const u8) !void {
        const refusal = f.guests.offer("desk", "d", .{ .id = id, .args = &.{ "ffmpeg", "{input}", "{output}" }, .url = "https://x/v", .output_ext = ".mkv", .needs = .{ .encoder = "libx264" } });
        try std.testing.expectEqual(null, refusal);
    }

    fn job(f: *TestFarm) *Job {
        return &f.hub.queue.jobs.items[0];
    }

    fn expectReport(f: *TestFarm, seen: *u64, part: []const u8) !void {
        const gpa = std.testing.allocator;
        const text = (try f.guests.nextReport(gpa, "desk", seen)).?;
        defer gpa.free(text);
        errdefer std.debug.print("{s}\n", .{text});
        try std.testing.expect(std.mem.find(u8, text, part) != null);
    }
};

test "a host's job goes through the queue, and the host hears what became of it" {
    var f: TestFarm = undefined;
    try f.init();
    defer f.deinit();
    var seen: u64 = 0;
    f.tick();
    try f.offer("a");
    f.tick();
    try std.testing.expectEqualStrings("desk", f.job().guest_of.?);
    try std.testing.expect(std.mem.find(u8, f.job().needs.?, "libx264") != null);
    try f.expectReport(&seen, "\"state\":\"rendering\"");
    f.job().state = .rendering;
    try f.job().setRunningOn(std.testing.allocator, "phone");
    try std.testing.expect(f.guests.note("a", .{ .state = .rendering, .device = "phone", .progress = "frame=5" }));
    f.tick();
    try f.expectReport(&seen, "frame=5");
    f.guests.pause("desk", .{ .id = "a", .paused = true });
    f.tick();
    try std.testing.expectEqual(.paused, f.job().state);
    try f.expectReport(&seen, "\"state\":\"paused\"");

    try std.testing.expect(f.guests.note("a", .{ .state = .failed, .device = "phone", .error_text = "ffmpeg", .log = "no" }));
    f.tick();
    try std.testing.expect(f.hub.queue.isEmpty());
    try f.expectReport(&seen, "\"error\":\"ffmpeg\",\"log\":\"no\"");
    // Its files are the guests' again, nobody else hears about it.
    try std.testing.expect(!f.guests.note("a", .{ .state = .failed, .device = "phone" }));
    f.guests.drop("desk", "a");
    f.tick();
    try std.testing.expect(!f.guests.has("desk", "a"));
}

test "a farm that can't reach anyone or has only itself and is paused gives the job back" {
    var f: TestFarm = undefined;
    try f.init();
    defer f.deinit();
    var seen: u64 = 0;
    f.tick();
    try f.offer("a");
    f.tick();
    try f.expectReport(&seen, "rendering");
    f.job().state = .failed;
    try f.job().setError(std.testing.allocator, constants.unreachable_error);
    f.tick();
    try f.expectReport(&seen, "\"state\":\"refused\"");
    f.tick();
    try std.testing.expect(!f.guests.has("desk", "a"));

    try f.offer("b");
    f.hub.devices.remotes[0].state = .offline;
    f.hub.pause = .on;
    f.tick();
    f.tick();
    try f.expectReport(&seen, "\"state\":\"refused\"");
    try std.testing.expect(f.hub.queue.isEmpty());
    try std.testing.expect(f.guests.room("desk", "d").paused);
}

test "a paused queue takes nothing, gives back what waits and lets the rest finish" {
    var f: TestFarm = undefined;
    try f.init();
    defer f.deinit();
    var seen: u64 = 0;
    f.tick();
    try f.offer("a");
    try f.offer("b");
    f.tick();
    f.job().state = .rendering;
    try f.job().setRunningOn(std.testing.allocator, "phone");
    _ = f.hub.queue.setPaused(true);
    f.tick();
    try f.expectReport(&seen, "\"id\":\"a\",\"state\":\"rendering\"");
    try f.expectReport(&seen, "\"id\":\"b\",\"state\":\"refused\"");
    try std.testing.expectEqual(1, f.hub.queue.jobs.items.len);
    try std.testing.expect(f.guests.room("desk", "d").busy and !f.guests.room("desk", "d").paused);
}

test "after a restart the device that had the job is asked for it" {
    var f: TestFarm = undefined;
    try f.init();
    defer f.deinit();
    f.tick();
    try f.offer("a");
    f.tick();
    f.job().state = .rendering;
    try f.job().setRunningOn(std.testing.allocator, "phone");
    f.tick();
    f.guests.stop();
    f.guests.deinit();
    try std.testing.expect(f.hub.queue.cancel(std.testing.allocator, "a"));
    f.guests = try .init(std.testing.allocator, std.testing.io, f.tmp.dir);
    f.tick();
    try std.testing.expect(f.job().state == .rendering and f.job().isOn("phone"));
    // It lost it, so it's like any other.
    _ = f.hub.queue.requeueFront(0);
    f.tick();
    try std.testing.expectEqual(null, f.guests.list.items[0].on);
}

test "hosts hear of every machine once, with the farms on the way, and of none that leads back here" {
    var f: TestFarm = undefined;
    try f.init();
    defer f.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqual(2, (try machinesOf(a, &f.hub, "me")).?.len);
    const behind = [_]Machine{
        .{ .id = "x", .free = true },
        .{ .id = "y", .via = &.{"other"}, .free = true },
        .{ .id = "z", .via = &.{ "other", "me" }, .free = true },
        .{ .id = "me", .free = true },
    };
    f.hub.devices.remotes[0].profile = .{ .id = "phone", .machines = &behind };
    f.hub.devices.remotes[0].slots = 1;
    const all = (try machinesOf(a, &f.hub, "me")).?;
    try std.testing.expectEqual(3, all.len);
    try std.testing.expect(all[0].is("me") and all[0].via.len == 0);
    try std.testing.expect(all[1].is("x") and all[1].goesThrough("phone") and all[1].free);
    // It has room for one only.
    try std.testing.expect(all[2].is("y") and all[2].goesThrough("other") and !all[2].free);
    f.hub.options.farm_renders = false;
    try std.testing.expectEqual(2, (try machinesOf(a, &f.hub, "me")).?.len);
    f.hub.farm = false;
    try std.testing.expectEqual(null, try machinesOf(a, &f.hub, "me"));
    f.hub.devices.remotes[0].profile = .{};
}
