//! What the daemon knows: the queue, the clients, the devices and the idle clock. Requests change it,
//! the main loop saves the files whose `*_dirty` flag is set.

const std = @import("std");
const Clients = @import("Clients.zig");
const constants = @import("constants.zig");
const Devices = @import("Devices.zig");
const Engine = @import("Engine.zig");
const fields = @import("fields.zig");
const Guests = @import("Guests.zig");
const Idle = @import("Idle.zig");
const job_file = @import("job_file.zig");
const Links = @import("Links.zig");
const log = @import("log.zig");
const Options = @import("options.zig").Options;
const pairing_rules = @import("pairing.zig");
const Pairing = @import("Pairing.zig");
const pausing = @import("pausing.zig");
const Queue = @import("Queue.zig");
const recovery = @import("recovery.zig");
const request = @import("request.zig");
const Trash = @import("Trash.zig");

const Hub = @This();
const Allocator = std.mem.Allocator;

gpa: Allocator,
queue: Queue = .{},
clients: Clients = .{},
devices: Devices = .{},
idle: Idle,
/// The sources finished renders want trashed.
trash: Trash = .{},
queue_dirty: bool = false,
devices_dirty: bool = false,
/// The device list is new, the main loop syncs the connections with it.
list_changed: bool = false,
/// The list in the state dir is newer, the main loop reads it.
list_file_changed: bool = false,
/// Whether this machine talks to others, see "Remote" in doc/DESIGN.md. Change it with `setRemote`.
remote: bool = false,
remote_dirty: bool = false,
/// Whether hosts' jobs go on to the devices in the list, see "Farms" in doc/DESIGN.md. Change it with `setFarm`.
farm: bool = false,
farm_dirty: bool = false,
/// What `tachytome set` changes, the main loop reads the file again when `options_changed`.
options: Options = .{},
options_changed: bool = false,
/// Whether this machine renders at all. Change it with `pausing.set`.
pause: pausing.Mode = .off,
pause_dirty: bool = false,
/// Id of the job here that was paused with the machine.
frozen: ?[]u8 = null,
/// The pid a `stop` request named, the main loop stops if it is its own.
stop_pid: ?u32 = null,
/// Temp outputs of jobs that were cancelled or replaced, `deleteLeftovers` deletes them.
leftovers: std.ArrayList([]u8) = .empty,
/// Set by the daemon, pairing requests are only logged without it.
pairing: ?*Pairing = null,
/// Set by the daemon, without it an unpaired device isn't told.
links: ?*Links = null,
/// Set by the daemon, without it no host can keep `local` from rendering.
guests: ?*Guests = null,
/// Set by the daemon, nothing is made without it.
engine: ?*Engine = null,

/// An empty hub. `exit_when_idle` is what the command line said.
pub fn init(gpa: Allocator, exit_when_idle: bool) Hub {
    return .{ .gpa = gpa, .idle = .{ .enabled = exit_when_idle } };
}

/// Frees everything.
pub fn deinit(hub: *Hub) void {
    for (hub.leftovers.items) |path| hub.gpa.free(path);
    hub.leftovers.deinit(hub.gpa);
    hub.setFrozen(null);
    hub.queue.deinit(hub.gpa);
    hub.clients.deinit(hub.gpa);
    hub.devices.deinit(hub.gpa);
    hub.trash.deinit(hub.gpa);
    hub.* = undefined;
}

fn pauseQueue(q: *Queue, paused: bool) bool {
    if (!q.setPaused(paused)) return false;
    log.info("queue {s}", .{if (paused) "paused" else "resumed"});
    return true;
}

/// Applies one request. A request that names nothing that exists is logged and changes nothing.
pub fn handle(hub: *Hub, req: *const request.Request) Allocator.Error!void {
    const gpa = hub.gpa;
    const q = &hub.queue;
    const client = req.client;
    const changed = switch (req.body) {
        .hello => |ffmpeg| blk: {
            try hub.clients.hello(gpa, client, ffmpeg);
            break :blk false;
        },
        .submit => |s| try q.submit(gpa, &s.job, s.at),
        .make => |make| blk: {
            // Handled before a crash, which only its file outlived.
            if (q.find(make.id) != null) {
                log.warn("make: job {s} is already queued", .{make.id});
            } else if (hub.engine) |engine| {
                try engine.add(make);
            } else {
                log.info("make needs the running daemon", .{});
            }
            break :blk false;
        },
        .replace => |job| blk: {
            try hub.noteLeftover(job.id);
            break :blk try q.replace(gpa, &job);
        },
        .settings => |set| try q.setSettings(gpa, set.id, set.text, set.writes, set.finish),
        .keep => |path| blk: {
            try hub.trash.keep(gpa, path);
            break :blk false;
        },
        .cancel => |id| blk: {
            try hub.noteLeftover(id);
            hub.noteFreed(id);
            if (hub.engine) |engine| if (engine.cancel(id)) break :blk false;
            break :blk q.cancel(gpa, id);
        },
        .move => |m| q.move(m.id, m.at),
        .hold => |id| q.hold(client, id),
        .unhold => |id| q.unhold(id),
        .queue_pause => pauseQueue(q, true),
        .queue_resume => pauseQueue(q, false),
        .machine_pause => |when_done| blk: {
            try pausing.set(hub, if (when_done) .when_done else .on);
            break :blk false;
        },
        .machine_resume => blk: {
            try pausing.set(hub, .off);
            break :blk false;
        },
        .pause => |id| q.pauseJob(id),
        .@"resume" => |id| q.resumeJob(id),
        .retry => |id| q.retry(id),
        .claim => |id| q.claim(client, id),
        .ack => |id| q.ack(gpa, client, id),
        .cut_claim => |c| try q.claimCut(gpa, client, c.id, c.path),
        .cut => |c| blk: {
            const is_known = q.finishCut(client, c.id, c.path, c.ok);
            if (is_known and !c.ok) log.warn("job {s}: its cut can't be made ({s}), sending the whole input", .{ c.id, c.reason orelse "no reason given" });
            break :blk is_known;
        },
        .devices => |config| blk: {
            if (try hub.devices.set(gpa, config)) {
                hub.devices_dirty = true;
                hub.list_changed = true;
            }
            break :blk false;
        },
        .stay => blk: {
            hub.idle.stay();
            break :blk false;
        },
        .stop => |pid| blk: {
            hub.stop_pid = pid;
            break :blk false;
        },
        .pair => |pair| blk: {
            if (hub.pairingFor(req)) |p| {
                hub.dropKept(p);
                p.pair(pair.address, pair.code);
            }
            break :blk false;
        },
        .pair_keep => |to| blk: {
            if (hub.pairingFor(req)) |p| p.keep(to);
            break :blk false;
        },
        .pair_drop => blk: {
            if (hub.pairingFor(req)) |p| hub.dropKept(p);
            break :blk false;
        },
        .ask => |address| blk: {
            if (hub.pairingFor(req)) |p| {
                hub.dropKept(p);
                p.askDevice(address);
            }
            break :blk false;
        },
        .ask_answer => |a| blk: {
            if (hub.pairingFor(req)) |p| p.answerAsk(a.id, a.yes);
            break :blk false;
        },
        .pair_code => blk: {
            if (hub.pairingFor(req)) |p| p.openWindow();
            break :blk false;
        },
        .unpair => |name| blk: {
            // The links need the key that `Pairing.unpair` deletes.
            if (hub.links) |links| links.unpair(&hub.devices, name);
            if (hub.pairingFor(req)) |p| p.unpair(name);
            break :blk false;
        },
        .rename => |r| try hub.rename(r.name, r.to),
        .remote => |on| blk: {
            if (on != hub.remote) {
                hub.setRemote(on);
                hub.remote_dirty = true;
            }
            break :blk false;
        },
        .options => blk: {
            hub.options_changed = true;
            break :blk false;
        },
        .list => blk: {
            hub.list_file_changed = true;
            break :blk false;
        },
        .farm => |on| blk: {
            if (on != hub.farm) {
                hub.setFarm(on);
                hub.farm_dirty = true;
            }
            break :blk false;
        },
    };
    hub.queue_dirty = hub.queue_dirty or changed;
}

/// The device of a job that is about to go has room again, and one that is off can be left alone.
fn noteFreed(hub: *Hub, id: []const u8) void {
    const job = hub.queue.jobs.items[hub.queue.find(id) orelse return];
    if (!job.isUnderway()) return;
    hub.devices_dirty = true;
    hub.list_changed = true;
}

/// A running job's temp output is deleted by whoever renders it. That of a `done` one belongs to the client that
/// finishes it, or is deleted here when the daemon would have. One that couldn't be moved stays.
fn noteLeftover(hub: *Hub, id: []const u8) Allocator.Error!void {
    const job = hub.queue.jobs.items[hub.queue.find(id) orelse return];
    if (job.isStuck() or (job.state != .failed and !job.needsFinishing())) return;
    try hub.leftovers.ensureUnusedCapacity(hub.gpa, 1);
    hub.leftovers.appendAssumeCapacity(try hub.gpa.dupe(u8, job.temp));
}

/// Deletes the leftovers of the requests just handled, except what another job writes to.
pub fn deleteLeftovers(hub: *Hub, io: std.Io) void {
    for (hub.leftovers.items) |path| {
        if (!hub.queue.writesTo(path)) recovery.deleteFile(io, path);
        hub.gpa.free(path);
    }
    hub.leftovers.clearRetainingCapacity();
}

/// Turns talking to other machines on or off. The connections to devices follow with the next `Links.sync`.
pub fn setRemote(hub: *Hub, on: bool) void {
    hub.remote = on;
    hub.list_changed = true;
    if (hub.links) |links| links.remote = on;
    if (hub.pairing) |p| p.setRemote(on);
    log.info("remote is {s}", .{if (on) "on" else "off"});
}

/// Turns handing on the jobs of hosts on or off, `farm.poll` moves the ones that are here.
pub fn setFarm(hub: *Hub, on: bool) void {
    hub.farm = on;
    if (on) hub.list_file_changed = true;
    hub.devices_dirty = true;
    log.info("farm is {s}", .{if (on) "on" else "off"});
}

/// Tells whoever waits for the job `id` how it's doing: clients through `jobs/<id>.json`, or its host.
pub fn report(hub: *Hub, io: std.Io, jobs_dir: std.Io.Dir, id: []const u8, status: job_file.Status) void {
    if (hub.guests) |guests| if (guests.note(id, status)) return;
    job_file.write(io, jobs_dir, hub.gpa, id, status);
}

/// Takes over `id`, allocated with `gpa`.
pub fn setFrozen(hub: *Hub, id: ?[]u8) void {
    if (hub.frozen) |old| hub.gpa.free(old);
    hub.frozen = id;
}

/// Gives up a pairing whose name was taken, and tells the device.
fn dropKept(hub: *Hub, p: *Pairing) void {
    var kept = p.takeKept() orelse return;
    defer kept.deinit();
    log.info("not keeping device {s} at {s}", .{ kept.name(), kept.address() });
    if (hub.links) |links| links.disown(kept.name(), kept.address(), kept.paired.psk);
}

/// An empty `wanted` gives back the name it paired under. Returns true when the queue changed. A refused rename changes nothing anywhere.
fn rename(hub: *Hub, name: []const u8, wanted: []const u8) Allocator.Error!bool {
    var buffer: [constants.name_max_bytes]u8 = undefined;
    const own_name = if (wanted.len > 0) wanted else if (hub.pairing) |p| p.ownNameOf(name, &buffer) else null;
    const to = own_name orelse {
        log.info("rename: it isn't known what {s} paired as", .{name});
        return false;
    };
    if (std.mem.eql(u8, name, to)) return false;
    if (std.mem.eql(u8, name, constants.local_device_name) or !pairing_rules.validName(to) or hub.devices.has(to)) {
        log.info("rename: {s} can't be called {s}", .{ name, to });
        return false;
    }
    if (hub.pairing) |p| if (!p.rename(name, to)) return false;
    log.info("{s} is called {s} now", .{ name, to });
    if (hub.links) |links| try links.rename(name, to);
    if (try hub.devices.rename(hub.gpa, name, to)) hub.devices_dirty = true;
    return hub.queue.renameDevice(hub.gpa, name, to);
}

/// Drops the claims and holds of clients that are gone, run after `Clients.refresh`.
pub fn releaseGone(hub: *Hub) void {
    const claims_changed = hub.queue.releaseClaims(hub.clients.alive.items);
    const changed = hub.queue.releaseHolds(hub.clients.alive.items) or claims_changed;
    hub.queue_dirty = hub.queue_dirty or changed;
}

/// The ffmpeg program `local` renders with.
pub fn localProgram(hub: *const Hub) []const u8 {
    return hub.clients.newestFfmpeg() orelse constants.default_ffmpeg;
}

/// Whether this machine renders, or is about to, for itself or for a host.
pub fn isRendering(hub: *const Hub) bool {
    return hub.queue.runningOn(constants.local_device_name) != null or hub.hasGuest();
}

/// Whether a host's job takes up this machine.
pub fn hasGuest(hub: *const Hub) bool {
    if (hub.queue.runningOn(constants.local_device_name)) |index| if (hub.queue.jobs.items[index].isGuest()) return true;
    return if (hub.guests) |guests| guests.isBusy() else false;
}

/// True while a client is alive, a job is left or being made, also one of a host, a pairing window is open or a pairing runs, which keeps
/// an idle-exit daemon running.
pub fn isBusy(hub: *const Hub) bool {
    const pairing_busy = if (hub.pairing) |p| p.isBusy() else false;
    const guests_busy = if (hub.guests) |guests| guests.needsDaemon() else false;
    const engine_busy = if (hub.engine) |engine| engine.isBusy() else false;
    return hub.clients.alive.items.len > 0 or !hub.queue.isEmpty() or pairing_busy or guests_busy or engine_busy;
}

fn pairingFor(hub: *const Hub, req: *const request.Request) ?*Pairing {
    return hub.pairing orelse {
        log.info("{t} needs the running daemon", .{std.meta.activeTag(req.body)});
        return null;
    };
}

/// Parses and applies one request, for tests.
pub fn handleText(hub: *Hub, text: []const u8) !void {
    var diag: fields.Diagnostic = .{};
    var req = try request.parse(hub.gpa, text, &diag);
    defer req.deinit();
    try hub.handle(&req);
}

const submit_a = "{\"type\":\"submit\",\"version\":1,\"client\":7,\"id\":\"a\",\"owner\":7,\"args\":[\"ffmpeg\"],\"input\":{\"path\":\"/v/a\"},\"temp\":\"/t/a\"}";
const submit_b = "{\"type\":\"submit\",\"version\":1,\"client\":7,\"id\":\"b\",\"owner\":7,\"args\":[\"ffmpeg\"],\"input\":{\"path\":\"/v/b\"},\"temp\":\"/t/b\"}";

test "requests change the queue and mark it dirty only when something changed" {
    var hub = init(std.testing.allocator, false);
    defer hub.deinit();
    try hub.handleText(submit_a);
    try hub.handleText(submit_b);
    try std.testing.expect(hub.queue_dirty);
    hub.queue_dirty = false;
    try hub.handleText("{\"type\":\"move\",\"version\":1,\"client\":7,\"id\":\"b\",\"at\":0}");
    try std.testing.expect(hub.queue_dirty);
    try std.testing.expectEqualStrings("b", hub.queue.jobs.items[0].id);
    hub.queue_dirty = false;
    try hub.handleText("{\"type\":\"cancel\",\"version\":1,\"client\":7,\"id\":\"nope\"}");
    try hub.handleText("{\"type\":\"hello\",\"version\":1,\"client\":7,\"ffmpeg\":\"ffmpeg\"}");
    try hub.handleText("{\"type\":\"pause\",\"version\":1,\"client\":7,\"id\":\"a\"}");
    try std.testing.expect(!hub.queue_dirty);
    hub.queue.jobs.items[1].state = .rendering;
    try hub.handleText("{\"type\":\"pause\",\"version\":1,\"client\":7,\"id\":\"a\"}");
    try std.testing.expect(hub.queue_dirty);
    try std.testing.expectEqual(@import("Job.zig").State.paused, hub.queue.jobs.items[1].state);
    hub.queue_dirty = false;
    try hub.handleText("{\"type\":\"resume\",\"version\":1,\"client\":7,\"id\":\"a\"}");
    try std.testing.expect(hub.queue_dirty);
    try std.testing.expectEqual(@import("Job.zig").State.rendering, hub.queue.jobs.items[1].state);
    try std.testing.expectEqualStrings("ffmpeg", hub.clients.ffmpegOf(7).?);
}

test "cancelling a failed job deletes its temp output, but not a finished one or one another job uses" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);
    var hub = init(gpa, false);
    defer hub.deinit();
    const jobs = [_]struct { id: []const u8, temp: []const u8 }{
        .{ .id = "failed", .temp = "failed" },
        .{ .id = "done", .temp = "done" },
        .{ .id = "old", .temp = "shared" },
        .{ .id = "new", .temp = "shared" },
    };
    for (jobs) |j| {
        const text = try std.fmt.allocPrint(gpa, "{{\"id\":\"{s}\",\"owner\":1,\"args\":[],\"input\":{{\"path\":\"p\"}},\"temp\":\"{s}/{s}\"}}", .{ j.id, dir, j.temp });
        defer gpa.free(text);
        var job = try @import("test_util.zig").job(gpa, text);
        defer job.deinit(gpa);
        _ = try hub.queue.submit(gpa, &job, null);
        try tmp.dir.writeFile(io, .{ .sub_path = j.temp, .data = "x" });
    }
    hub.queue.jobs.items[0].state = .failed;
    hub.queue.jobs.items[1].state = .done;
    hub.queue.jobs.items[2].state = .failed;
    try hub.handleText("{\"type\":\"cancel\",\"version\":1,\"client\":7,\"id\":\"failed\"}");
    try hub.handleText("{\"type\":\"cancel\",\"version\":1,\"client\":7,\"id\":\"done\"}");
    try hub.handleText("{\"type\":\"cancel\",\"version\":1,\"client\":7,\"id\":\"old\"}");
    hub.deleteLeftovers(io);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "failed", .{}));
    for ([_][]const u8{ "done", "shared" }) |name| _ = try tmp.dir.statFile(io, name, .{});
    try std.testing.expectEqual(@as(usize, 1), hub.queue.jobs.items.len);
}

test "replacing a render the daemon was about to finish deletes its old output" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);
    var hub = init(gpa, false);
    defer hub.deinit();
    for ([_][2][]const u8{ .{ "submit", "old" }, .{ "replace", "new" } }) |step| {
        const text = try std.fmt.allocPrint(gpa, "{{\"type\":\"{s}\",\"version\":1,\"client\":7,\"id\":\"a\",\"owner\":1,\"args\":[],\"input\":{{\"path\":\"p\"}},\"temp\":\"{s}/{s}\",\"finish\":{{\"output\":\"/o\",\"sources\":[]}}}}", .{ step[0], dir, step[1] });
        defer gpa.free(text);
        try tmp.dir.writeFile(io, .{ .sub_path = step[1], .data = "x" });
        try hub.handleText(text);
        hub.queue.jobs.items[0].state = .done;
    }
    hub.deleteLeftovers(io);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "old", .{}));
    _ = try tmp.dir.statFile(io, "new", .{});
}

test "cancelling a job that is being cut says its device is free" {
    var hub = init(std.testing.allocator, false);
    defer hub.deinit();
    for ([_]bool{ false, true }) |is_cutting| {
        try hub.handleText(submit_a);
        if (is_cutting) hub.queue.jobs.items[0].state = .cutting;
        hub.devices_dirty = false;
        try hub.handleText("{\"type\":\"cancel\",\"version\":1,\"client\":7,\"id\":\"a\"}");
        try std.testing.expectEqual(is_cutting, hub.devices_dirty);
    }
}

test "claim and ack use the client of the request" {
    var hub = init(std.testing.allocator, false);
    defer hub.deinit();
    try hub.handleText(submit_a);
    hub.queue.jobs.items[0].state = .done;
    try hub.handleText("{\"type\":\"claim\",\"version\":1,\"client\":7,\"id\":\"a\"}");
    try std.testing.expectEqual(@as(?u32, 7), hub.queue.jobs.items[0].claimed);
    try hub.handleText("{\"type\":\"ack\",\"version\":1,\"client\":8,\"id\":\"a\"}");
    try std.testing.expectEqual(@as(usize, 1), hub.queue.jobs.items.len);
    try hub.handleText("{\"type\":\"ack\",\"version\":1,\"client\":7,\"id\":\"a\"}");
    try std.testing.expectEqual(@as(usize, 0), hub.queue.jobs.items.len);
}

test "devices are stored and marked dirty once" {
    var hub = init(std.testing.allocator, false);
    defer hub.deinit();
    const text = "{\"type\":\"devices\",\"version\":1,\"client\":7,\"grace\":60,\"unreachable\":\"next\",\"list\":[{\"name\":\"local\",\"addresses\":[],\"on\":true}]}";
    try hub.handleText(text);
    try std.testing.expect(hub.devices_dirty);
    try std.testing.expectEqual(@as(usize, 1), hub.devices.config.list.len);
    hub.devices_dirty = false;
    try hub.handleText(text);
    try std.testing.expect(!hub.devices_dirty);
}

test "a device takes a new name, but not local's, a bad one or another device's" {
    var hub = init(std.testing.allocator, false);
    defer hub.deinit();
    try hub.handleText("{\"type\":\"devices\",\"version\":1,\"client\":7,\"grace\":60,\"unreachable\":\"next\",\"list\":[{\"name\":\"localhost\",\"addresses\":[\"a\"],\"on\":true},{\"name\":\"nas\",\"addresses\":[\"b\"],\"on\":true},{\"name\":\"local\",\"addresses\":[],\"on\":true}]}");
    hub.devices.remotes[0].last_seen = 5;
    hub.devices_dirty = false;
    const refused = [_][2][]const u8{ .{ "localhost", "local" }, .{ "localhost", "my phone" }, .{ "localhost", "nas" }, .{ "local", "pc" }, .{ "nas", "nas" }, .{ "nobody", "phone" }, .{ "nas", "" } };
    for (refused) |names| {
        try std.testing.expect(!try hub.rename(names[0], names[1]));
        try std.testing.expect(!hub.devices_dirty);
    }
    try hub.handleText("{\"type\":\"rename\",\"version\":1,\"client\":7,\"name\":\"localhost\",\"to\":\"phone\"}");
    try std.testing.expect(hub.devices_dirty);
    try std.testing.expectEqualStrings("phone", hub.devices.config.list[0].name);
    try std.testing.expectEqualStrings("nas", hub.devices.config.list[1].name);
    try std.testing.expectEqual(5, hub.devices.remotes[0].last_seen.?);
}

test "remote is off until asked for, and saved only when it changes" {
    var hub = init(std.testing.allocator, false);
    defer hub.deinit();
    try hub.handleText("{\"type\":\"remote\",\"version\":1,\"client\":7,\"on\":false}");
    try std.testing.expect(!hub.remote and !hub.remote_dirty);
    try hub.handleText("{\"type\":\"remote\",\"version\":1,\"client\":7,\"on\":true}");
    try std.testing.expect(hub.remote and hub.remote_dirty and hub.list_changed);
}

test "stay turns the idle exit off" {
    var hub = init(std.testing.allocator, true);
    defer hub.deinit();
    try std.testing.expect(hub.idle.enabled);
    try hub.handleText("{\"type\":\"stay\",\"version\":1,\"client\":7}");
    try std.testing.expect(!hub.idle.enabled);
}

test "releaseGone frees the claims and holds of clients that are not alive" {
    var hub = init(std.testing.allocator, false);
    defer hub.deinit();
    try hub.handleText(submit_a);
    try hub.handleText(submit_b);
    hub.queue.jobs.items[0].state = .done;
    try hub.handleText("{\"type\":\"claim\",\"version\":1,\"client\":7,\"id\":\"a\"}");
    try hub.handleText("{\"type\":\"hold\",\"version\":1,\"client\":7,\"id\":\"b\"}");
    hub.queue_dirty = false;
    try hub.clients.alive.append(hub.gpa, 7);
    hub.releaseGone();
    try std.testing.expect(!hub.queue_dirty);
    hub.clients.alive.clearRetainingCapacity();
    hub.releaseGone();
    try std.testing.expect(hub.queue_dirty);
    try std.testing.expectEqual(@as(?u32, null), hub.queue.jobs.items[0].claimed);
    try std.testing.expectEqual(@as(?u32, null), hub.queue.jobs.items[1].held_by);
}

test "the hub is busy with a client or a job" {
    var hub = init(std.testing.allocator, true);
    defer hub.deinit();
    try std.testing.expect(!hub.isBusy());
    try hub.clients.alive.append(hub.gpa, 1);
    try std.testing.expect(hub.isBusy());
    hub.clients.alive.clearRetainingCapacity();
    try hub.handleText(submit_a);
    try std.testing.expect(hub.isBusy());
}
