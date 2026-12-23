//! A farm hands the jobs of its hosts on to the devices in its list, see "Farms" in doc/DESIGN.md. Such a job is
//! both a `Guest`, which talks to the host, and one in the queue, which finds it a machine like any other. This
//! keeps the two together.

const std = @import("std");
const constants = @import("constants.zig");
const Guest = @import("Guest.zig");
const Guests = @import("Guests.zig");
const Hosts = @import("Hosts.zig");
const Hub = @import("Hub.zig");
const Job = @import("Job.zig");
const Links = @import("Links.zig");
const Local = @import("Local.zig");
const log = @import("log.zig");
const recovery = @import("recovery.zig");
const wire = @import("wire.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Call every tick, after the renders were followed and before jobs are handed out. Also when this is no farm,
/// one that was turned off has jobs to take back.
pub fn poll(io: Io, hub: *Hub, local: *const Local, links: ?*Links) void {
    const guests = hub.guests orelse return;
    var arena: std.heap.ArenaAllocator = .init(hub.gpa);
    defer arena.deinit();
    measure(arena.allocator(), hub, guests) catch |e| return log.err("cannot run the farm: {t}", .{e});
    guests.lock();
    defer guests.unlock();
    for (guests.list.items) |guest| {
        if (guest.farmed) {
            follow(io, hub, guests, guest, local, links);
        } else if (hub.farm and guest.state == .ready and guest.render == null and !guest.dropping and !guest.returning) {
            enqueue(arena.allocator(), io, hub, guest) catch |e| {
                log.warn("job {s}: cannot queue it: {t}", .{ guest.offer.id, e });
                guests.failed(guest, constants.transfer_error, "the farm cannot queue it");
            };
        }
    }
}

/// The machines whose abilities hosts hear about, this one alone when it is no farm.
pub fn workers(arena: Allocator, hub: *const Hub) Allocator.Error![]const Hosts.Worker {
    const here: Hosts.Worker = .{ .name = constants.local_device_name, .caps = hub.devices.offered() };
    const list = hub.devices.config.list;
    if (!hub.farm or list.len == 0) return arena.dupe(Hosts.Worker, &.{here});
    var found: std.ArrayList(Hosts.Worker) = .empty;
    for (list, hub.devices.remotes) |entry, remote| {
        if (!entry.on) continue;
        if (isLocal(entry.name)) {
            try found.append(arena, here);
        } else if (remote.paired and !remote.is_farm) {
            try found.append(arena, .{ .name = entry.name, .caps = remote.caps });
        }
    }
    return found.items;
}

/// Tells `guests` how much room there is.
fn measure(arena: Allocator, hub: *Hub, guests: *Guests) Allocator.Error!void {
    if (!hub.farm) return guests.setFarm(null);
    var names: std.ArrayList([]const u8) = .empty;
    var has_local = hub.devices.config.list.len == 0;
    for (hub.devices.config.list, hub.devices.remotes) |entry, remote| {
        if (!entry.on) continue;
        if (isLocal(entry.name)) {
            has_local = true;
            continue;
        }
        if (!remote.paired or remote.is_farm) continue;
        // One that is busy with something else may be for a while.
        const is_ours = remote.state == .busy and hub.queue.runningOn(entry.name) != null;
        if (remote.state == .idle or is_ours) try names.append(arena, entry.name);
    }
    if (has_local and hub.pause == .off and !guests.isBusy()) try names.append(arena, constants.local_device_name);
    var own_jobs: usize = 0;
    for (names.items) |name| own_jobs += @intFromBool(hub.queue.ownOn(name) != null);
    try guests.setFarm(.{ .workers = names.items, .own_jobs = own_jobs, .is_paused = names.items.len == 0 and has_local and hub.pause != .off });
}

fn enqueue(arena: Allocator, io: Io, hub: *Hub, guest: *Guest) !void {
    const offer = &guest.offer;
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
    };
    if (!try hub.queue.submit(hub.gpa, &job, null)) return error.AlreadyQueued;
    guest.farmed = true;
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
    if (guest.isActive() and guest.state == .rendering) guest.state = .ready;
}

fn followJob(io: Io, hub: *Hub, guests: *Guests, guest: *Guest, job: *Job) void {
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
            // The host may know a machine that can be reached.
            if (std.mem.eql(u8, reason, constants.unreachable_error)) return guests.giveBack(guest);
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
        poll(std.testing.io, &f.hub, &f.local, null);
        _ = f.guests.poll(0, 0);
    }

    fn offer(f: *TestFarm, id: []const u8) !void {
        const refusal = f.guests.offer("desk", .{ .id = id, .args = &.{ "ffmpeg", "{input}", "{output}" }, .url = "https://x/v", .output_ext = ".mkv", .needs = .{ .encoder = "libx264" } });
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
    try std.testing.expect(f.guests.room("desk").paused);
}

test "hosts hear of every machine that is on, never of another farm" {
    var f: TestFarm = undefined;
    try f.init();
    defer f.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqual(2, (try workers(arena.allocator(), &f.hub)).len);
    f.hub.devices.remotes[0].is_farm = true;
    const rest = try workers(arena.allocator(), &f.hub);
    try std.testing.expectEqual(1, rest.len);
    try std.testing.expectEqualStrings(constants.local_device_name, rest[0].name);
}
