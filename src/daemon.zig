//! The daemon's life: lock, status beat, requests, clients, saved files, and a clean stop.

const std = @import("std");
const builtin = @import("builtin");
const atomic_file = @import("atomic_file.zig");
const cli = @import("cli.zig");
const constants = @import("constants.zig");
const Cutter = @import("Cutter.zig");
const Cuts = @import("Cuts.zig");
const dispatch = @import("dispatch.zig");
const device_list = @import("device_list.zig");
const Engine = @import("Engine.zig");
const errands = @import("errands.zig");
const farm = @import("farm.zig");
const Finisher = @import("Finisher.zig");
const GuestList = @import("GuestList.zig");
const Guests = @import("Guests.zig");
const Hub = @import("Hub.zig");
const inbox = @import("inbox.zig");
const job_file = @import("job_file.zig");
const Links = @import("Links.zig");
const Local = @import("Local.zig");
const made_files = @import("made_files.zig");
const log = @import("log.zig");
const option_file = @import("options.zig");
const own_name = @import("own_name.zig");
const Pairing = @import("Pairing.zig");
const pairing_file = @import("pairing_file.zig");
const pausing = @import("pausing.zig");
const peer_id = @import("peer_id.zig");
const Prober = @import("Prober.zig");
const Queue = @import("Queue.zig");
const recovery = @import("recovery.zig");
const signals = @import("signals.zig");
const state_dir = @import("state_dir.zig");
const status = @import("status.zig");
const switch_file = @import("switch_file.zig");
const version = @import("version.zig");

const Io = std.Io;

/// What the main loop drives besides the hub.
const Parts = struct {
    prober: *Prober,
    default_prober: *Prober,
    local: *Local,
    pairing: *Pairing,
    links: *Links,
    guests: *Guests,
    finisher: *Finisher,
    engine: *Engine,
    cutter: *Cutter,
    /// The path of `daemon/`.
    daemon_path: []const u8,
    /// In hex.
    own_id: []const u8,
};

const Dirs = struct {
    state: Io.Dir,
    daemon: Io.Dir,
    in: Io.Dir,
    clients: Io.Dir,
    jobs: Io.Dir,
    making: Io.Dir,
    answers: Io.Dir,

    fn forEngine(dirs: Dirs) Engine.Dirs {
        return .{ .making = dirs.making, .answers = dirs.answers };
    }

    fn forFinisher(dirs: Dirs) Finisher.Dirs {
        return .{ .state = dirs.state, .clients = dirs.clients, .jobs = dirs.jobs };
    }
};

/// Runs the daemon until a stop is requested. Returns the exit code, 0 also when another daemon already runs.
pub fn run(init: std.process.Init, options: cli.DaemonOptions) !u8 {
    const io = init.io;
    const state = try state_dir.resolve(init.gpa, builtin.os.tag, init.environ_map);
    defer init.gpa.free(state);
    const daemon_path = try std.fmt.allocPrint(init.gpa, "{s}{c}{s}", .{ state, Io.Dir.path.sep, constants.daemon_dir_name });
    defer init.gpa.free(daemon_path);
    try Io.Dir.cwd().createDirPath(io, daemon_path);
    var state_dir_handle = try Io.Dir.cwd().openDir(io, state, .{});
    defer state_dir_handle.close(io);
    var dir = try Io.Dir.cwd().openDir(io, daemon_path, .{ .iterate = true });
    defer dir.close(io);
    try dir.createDirPath(io, constants.in_dir_name);
    try dir.createDirPath(io, constants.clients_dir_name);
    try dir.createDirPath(io, constants.jobs_dir_name);
    try dir.createDirPath(io, constants.making_dir_name);
    try dir.createDirPath(io, constants.answers_dir_name);
    for (constants.made_dir_names) |name| try dir.createDirPath(io, name);
    var in_dir = try dir.openDir(io, constants.in_dir_name, .{ .iterate = true });
    defer in_dir.close(io);
    var clients_dir = try dir.openDir(io, constants.clients_dir_name, .{ .iterate = true });
    defer clients_dir.close(io);
    var jobs_dir = try dir.openDir(io, constants.jobs_dir_name, .{ .iterate = true });
    defer jobs_dir.close(io);
    var making_dir = try dir.openDir(io, constants.making_dir_name, .{ .iterate = true });
    defer making_dir.close(io);
    var answers_dir = try dir.openDir(io, constants.answers_dir_name, .{ .iterate = true });
    defer answers_dir.close(io);

    const lock_file = try acquireLock(io, dir) orelse {
        log.info("already running", .{});
        if (!options.exit_when_idle) askToStay(io, in_dir);
        return 0;
    };
    defer lock_file.close(io);

    try log.attachFile(dir);
    defer log.deinit();
    signals.install();
    log.info("started {s}, pid {d}, state dir {s}", .{ version.current, processId(), state });
    state_dir.makePrivate(io, dir) catch |e| log.warn("other users may be able to read {s}: {t}", .{ daemon_path, e });
    var hub = Hub.init(init.gpa, options.exit_when_idle);
    defer hub.deinit();
    var finisher = Finisher.init(init.gpa);
    try loadQueue(io, dir, &hub);
    recallDevices(io, init.gpa, dir, &hub);
    hub.trash.load(init.gpa, io, dir);
    job_file.sweep(io, jobs_dir, &hub.queue);
    const path_env = init.environ_map.get("PATH") orelse init.environ_map.get("Path");
    var prober = Prober.init(init.gpa, path_env);
    defer prober.deinit();
    var default_prober = Prober.init(init.gpa, path_env);
    default_prober.subject = .default;
    defer default_prober.deinit();
    var local = Local.init(init.gpa);
    defer local.deinit();
    removePairingFile(io, dir);
    var guests = try Guests.init(init.gpa, io, dir);
    defer guests.deinit();
    hub.guests = &guests;
    defer hub.guests = null;
    var name_buf: [constants.name_max_bytes]u8 = undefined;
    const name = own_name.read(&name_buf, init.environ_map);
    var pairing = try Pairing.init(init.gpa, io, dir, name, Pairing.portFrom(init.environ_map.get(constants.port_env)), &guests);
    defer pairing.deinit();
    hub.pairing = &pairing;
    defer hub.pairing = null;
    const own_id = peer_id.toHex(pairing.own_id);
    var links = Links.init(init.gpa, io, pairing.keys_dir, pairing.ownName(), &own_id);
    defer links.deinit();
    hub.links = &links;
    defer hub.links = null;
    hub.setRemote(switch_file.read(io, dir, constants.remote_name));
    if (switch_file.read(io, dir, constants.pause_name)) try pausing.set(&hub, .on);
    hub.pause_dirty = false;
    if (switch_file.read(io, dir, constants.farm_name)) hub.setFarm(true);
    hub.options = option_file.read(io, dir);
    if (hub.options.on_restart == .@"give-back") guests.giveBackAll();
    const dirs: Dirs = .{
        .state = state_dir_handle,
        .daemon = dir,
        .in = in_dir,
        .clients = clients_dir,
        .jobs = jobs_dir,
        .making = making_dir,
        .answers = answers_dir,
    };
    var cutter: Cutter = .init(init.gpa);
    defer cutter.deinit();
    var engine: Engine = .init(init.gpa);
    defer engine.deinit();
    engine.load(io, dirs.forEngine(), &hub.queue);
    hub.engine = &engine;
    defer hub.engine = null;
    mainLoop(io, init.gpa, dirs, &hub, .{
        .prober = &prober,
        .default_prober = &default_prober,
        .local = &local,
        .pairing = &pairing,
        .links = &links,
        .guests = &guests,
        .finisher = &finisher,
        .engine = &engine,
        .cutter = &cutter,
        .daemon_path = daemon_path,
        .own_id = &own_id,
    });
    removePairingFile(io, dir);
    guests.stop();
    local.stop(io, &hub, jobs_dir);
    finisher.stop(io, &hub, dirs.forFinisher());
    job_file.sweep(io, jobs_dir, &hub.queue);
    saveChanged(io, dir, &hub);
    status.remove(io, dir) catch |e| log.warn("could not remove {s}: {t}", .{ constants.status_name, e });
    log.info("stopped", .{});
    signals.markFinished();
    return 0;
}

/// Takes the exclusive lock on `lock` in `dir`, the OS drops it when the process dies.
/// Returns null when another process holds it. The caller closes the file to release it.
pub fn acquireLock(io: Io, dir: Io.Dir) !?Io.File {
    const file = dir.createFile(io, constants.lock_name, .{
        .truncate = false,
        .lock = .exclusive,
        .lock_nonblocking = true,
    }) catch |e| switch (e) {
        error.WouldBlock => return null,
        else => return e,
    };
    return file;
}

fn mainLoop(io: Io, gpa: std.mem.Allocator, dirs: Dirs, hub: *Hub, parts: Parts) void {
    const pid = processId();
    var last_beat_ms: i64 = 0;
    var was_doing: status.Doing = .{};
    var client_checks: ClientChecks = .{};
    var cuts: Cuts = .{};
    defer cuts.deinit(gpa);
    var guest_list: GuestList = .{};
    var first = true;
    var last_sweep_ms: ?i64 = null;
    while (!signals.stopRequested()) {
        const now_ms = Io.Clock.awake.now(io).toMilliseconds();
        const doing: status.Doing = .{ .is_rendering = hub.isRendering(), .has_guest = hub.hasGuest(), .pause = hub.pause, .is_queue_paused = hub.queue.paused };
        if (first or !std.meta.eql(doing, was_doing) or now_ms - last_beat_ms >= constants.beat_interval_s * 1000) {
            const unix = Io.Clock.real.now(io).toSeconds();
            status.write(io, dirs.daemon, pid, parts.pairing.port, unix, doing) catch |e| log.warn("could not write {s}: {t}", .{ constants.status_name, e });
            last_beat_ms = now_ms;
            was_doing = doing;
        }
        const unix_ms = Io.Clock.real.now(io).toMilliseconds();
        if (client_checks.isDue(now_ms, unix_ms)) checkClients(io, gpa, dirs.clients, hub, unix_ms);
        takeRequests(io, gpa, dirs, hub, parts.engine);
        parts.engine.poll(io, hub);
        hub.deleteLeftovers(io);
        if (hub.list_file_changed) readList(io, gpa, dirs.state, hub);
        if (hub.options_changed) {
            hub.options_changed = false;
            hub.options = option_file.read(io, dirs.daemon);
            log.info("options read", .{});
        }
        // Before a device can list the jobs it has from this farm, unknown ones are dropped there.
        if (first) farm.poll(io, hub, parts.local, parts.links, parts.own_id);
        parts.local.poll(io, hub, dirs.jobs);
        parts.prober.poll(io, now_ms, hub);
        pollDevices(io, dirs.daemon, now_ms, hub, parts);
        parts.cutter.poll(io, hub);
        errands.poll(io, hub, parts.links, dirs.jobs, now_ms);
        farm.poll(io, hub, parts.local, parts.links, parts.own_id);
        dispatch.run(io, hub, parts.local, parts.links, dirs.jobs, now_ms);
        if (parts.guests.poll(now_ms, Io.Clock.real.now(io).toSeconds())) hub.devices_dirty = true;
        pausing.poll(hub);
        // Which machines of a farm are free changes with every job.
        if (first or hub.devices_dirty or hub.farm) publish(gpa, hub, parts);
        parts.finisher.poll(io, hub, dirs.forFinisher(), now_ms);
        if (hub.queue_dirty) job_file.sweep(io, dirs.jobs, &hub.queue);
        if (first or hub.queue_dirty) cuts.sweep(gpa, io, &hub.queue) catch |e| log.err("cannot follow the cuts: {t}", .{e});
        saveChanged(io, dirs.daemon, hub);
        parts.engine.settle(io, dirs.forEngine());
        parts.engine.tell(io, dirs.forEngine(), now_ms);
        if (last_sweep_ms == null or now_ms - last_sweep_ms.? >= constants.answers_sweep_ms) {
            last_sweep_ms = now_ms;
            Engine.sweepAnswers(io, dirs.answers);
            for (constants.made_dir_names) |name| made_files.sweep(gpa, io, hub, .{ .state = dirs.state, .clients = dirs.clients, .daemon = dirs.daemon }, parts.daemon_path, name);
        }
        guest_list.poll(io, gpa, dirs.daemon, parts.guests, now_ms);
        if (hub.stop_pid) |stop_pid| {
            hub.stop_pid = null;
            // One left for a daemon that was already gone must not stop this one.
            if (stop_pid == pid) {
                log.info("asked to stop", .{});
                signals.requestStop();
                continue;
            }
        }
        if (hub.idle.shouldExit(now_ms, hub.isBusy())) {
            log.info("idle for {d} s, exiting", .{@divTrunc(constants.idle_exit_ms, 1000)});
            signals.requestStop();
            continue;
        }
        first = false;
        io.sleep(.fromMilliseconds(constants.tick_ms), .awake) catch return;
    }
}

/// Takes the list a client or `tachytome add` wrote. The options come from clients, without one they stay.
fn readList(io: Io, gpa: std.mem.Allocator, dir: Io.Dir, hub: *Hub) void {
    hub.list_file_changed = false;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const list = device_list.read(arena.allocator(), io, dir) catch |e| return log.warn("cannot read {s}: {t}", .{ constants.device_list_name, e });
    const is_new = hub.devices.set(gpa, .{
        .list = list,
        .grace_s = hub.devices.config.grace_s,
        .on_unreachable = hub.devices.config.on_unreachable,
    }) catch |e| return log.err("cannot use the device list: {t}", .{e});
    if (!is_new) return;
    hub.devices_dirty = true;
    hub.list_changed = true;
}

/// Takes what the devices could do from the last daemon's `devices.json`, this one will replace it.
fn recallDevices(io: Io, gpa: std.mem.Allocator, dir: Io.Dir, hub: *Hub) void {
    const text = dir.readFileAlloc(io, constants.devices_name, gpa, .limited(constants.devices_max_bytes)) catch |e| {
        if (e != error.FileNotFound) log.warn("cannot read {s}: {t}", .{ constants.devices_name, e });
        return;
    };
    defer gpa.free(text);
    hub.devices.recall(gpa, text) catch |e| log.warn("cannot use the old {s}: {t}", .{ constants.devices_name, e });
}

fn publish(gpa: std.mem.Allocator, hub: *const Hub, parts: Parts) void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const machines = farm.machinesOf(arena.allocator(), hub, parts.own_id) catch |e| return log.err("cannot tell the hosts what this machine can do: {t}", .{e});
    parts.pairing.publish(hub.devices.offered(), .{ .id = parts.own_id, .version = version.current, .machines = machines });
}

/// Pairing and the connections to devices, which follow the list and the keys.
fn pollDevices(io: Io, dir: Io.Dir, now_ms: i64, hub: *Hub, parts: Parts) void {
    const links = parts.links;
    if (links.takeKeysChanged()) parts.pairing.refreshKeys();
    const keys_changed = parts.pairing.poll(dir, now_ms);
    if (keys_changed or hub.list_changed) {
        hub.list_changed = false;
        if (links.sync(&hub.devices, &hub.queue)) hub.devices_dirty = true;
    }
    if (links.poll(&hub.devices)) hub.devices_dirty = true;
    // Only hosts care about the ffmpeg in PATH, and mostly it is the one `local` uses.
    const is_default = std.mem.eql(u8, hub.localProgram(), constants.default_ffmpeg);
    if (parts.pairing.has_keys and !is_default) parts.default_prober.poll(io, now_ms, hub);
}

/// When the client files are looked at. After the wall clock jumped every file looks old, so the clients get
/// time to touch theirs again first.
const ClientChecks = struct {
    next_ms: ?i64 = null,
    offset_ms: i64 = 0,

    /// Call every tick with the awake and the wall clock.
    fn isDue(checks: *ClientChecks, now_ms: i64, unix_ms: i64) bool {
        const offset_ms = unix_ms - now_ms;
        const jumped = offset_ms - checks.offset_ms > constants.clock_jump_ms;
        checks.offset_ms = offset_ms;
        if (checks.next_ms) |next_ms| {
            if (jumped) checks.next_ms = now_ms + constants.client_stale_ms;
            if (jumped or now_ms < next_ms) return false;
        }
        checks.next_ms = now_ms + constants.clients_check_interval_ms;
        return true;
    }
};

fn checkClients(io: Io, gpa: std.mem.Allocator, dir: Io.Dir, hub: *Hub, unix_ms: i64) void {
    hub.clients.refresh(gpa, io, dir, unix_ms) catch |e| {
        log.warn("cannot read {s}: {t}", .{ constants.clients_dir_name, e });
        return;
    };
    hub.releaseGone();
}

/// Reads `queue.json` into `hub`. A missing file is an empty queue, one that can't be used is kept as
/// `queue.json.bad` and the queue starts empty. One with some bad jobs is copied there and the good ones load.
/// Fails when it can't be kept, the next save would replace it.
/// Jobs left rendering here go back to the front, see `recovery.recover`, then jobs that lost their URL
/// headers in the restart are failed.
pub fn loadQueue(io: Io, dir: Io.Dir, hub: *Hub) !void {
    const gpa = hub.gpa;
    const bytes = dir.readFileAlloc(io, constants.queue_name, gpa, .limited(constants.queue_max_bytes)) catch |e| {
        if (e == error.FileNotFound) return;
        return keepBadQueue(io, dir, e);
    };
    defer gpa.free(bytes);
    var queue = Queue.parse(gpa, bytes) catch |e| return keepBadQueue(io, dir, e);
    const incomplete = queue.incomplete;
    if (incomplete) copyBadQueue(io, dir, bytes) catch |e| {
        queue.deinit(gpa);
        return e;
    };
    const recovered = recovery.recover(&queue, recovery.System{ .io = io });
    const lost = queue.failLostHeaders(gpa) catch |e| {
        queue.deinit(gpa);
        return e;
    };
    hub.queue.deinit(gpa);
    hub.queue = queue;
    hub.queue_dirty = recovered or lost or incomplete;
    log.info("{d} jobs read from {s}", .{ queue.jobs.items.len, constants.queue_name });
}

/// Out of memory says nothing about the file, so it stays where it is.
fn keepBadQueue(io: Io, dir: Io.Dir, reason: anyerror) !void {
    if (reason == error.OutOfMemory) return reason;
    dir.rename(constants.queue_name, dir, constants.queue_bad_name, io) catch |e| {
        log.err("cannot use {s}: {t}, and cannot keep it as {s}", .{ constants.queue_name, reason, constants.queue_bad_name });
        return e;
    };
    log.warn("cannot use {s}: {t}, kept as {s}, starting empty", .{ constants.queue_name, reason, constants.queue_bad_name });
}

/// Before recovery, which may delete files the queue names.
fn copyBadQueue(io: Io, dir: Io.Dir, bytes: []const u8) !void {
    atomic_file.write(io, dir, constants.queue_bad_name, bytes) catch |e| {
        log.err("cannot use every job in {s}, and cannot keep a copy as {s}", .{ constants.queue_name, constants.queue_bad_name });
        return e;
    };
    log.warn("cannot use every job in {s}, a copy is kept as {s}", .{ constants.queue_name, constants.queue_bad_name });
}

/// Handles the requests. The queue is saved before they are deleted, and before a job of theirs can start.
fn takeRequests(io: Io, gpa: std.mem.Allocator, dirs: Dirs, hub: *Hub, engine: *Engine) void {
    var names = inbox.handle(io, dirs.in, gpa, hub);
    defer names.deinit(gpa);
    // The flag stays set, the rest of the tick goes by it.
    if (names.items.len > 0 and hub.queue_dirty) saveFile(io, dirs.daemon, gpa, constants.queue_name, hub.queue.render(gpa));
    engine.save(io, dirs.forEngine());
    inbox.delete(io, dirs.in, names);
}

/// Writes `queue.json`, `trash.json`, `devices.json`, `remote.json`, `farm.json` and `pause.json` when they changed, each once. A failed write is logged, the next change retries.
pub fn saveChanged(io: Io, dir: Io.Dir, hub: *Hub) void {
    if (hub.queue_dirty) {
        hub.queue_dirty = false;
        saveFile(io, dir, hub.gpa, constants.queue_name, hub.queue.render(hub.gpa));
    }
    hub.trash.save(hub.gpa, io, dir);
    if (hub.remote_dirty) {
        hub.remote_dirty = false;
        saveSwitch(io, dir, constants.remote_name, hub.remote);
    }
    if (hub.farm_dirty) {
        hub.farm_dirty = false;
        saveSwitch(io, dir, constants.farm_name, hub.farm);
    }
    if (hub.pause_dirty) {
        hub.pause_dirty = false;
        // After a restart there is no render to wait for.
        saveSwitch(io, dir, constants.pause_name, hub.pause != .off);
    }
    if (hub.devices_dirty) {
        hub.devices_dirty = false;
        saveFile(io, dir, hub.gpa, constants.devices_name, hub.devices.render(hub.gpa, &hub.queue, .{ .has_guest = hub.hasGuest(), .is_paused = hub.pause == .on }));
    }
}

fn saveFile(io: Io, dir: Io.Dir, gpa: std.mem.Allocator, name: []const u8, rendered: anyerror![]u8) void {
    const text = rendered catch |e| {
        log.err("cannot render {s}: {t}", .{ name, e });
        return;
    };
    defer gpa.free(text);
    atomic_file.write(io, dir, name, text) catch |e| log.warn("could not write {s}: {t}", .{ name, e });
}

fn saveSwitch(io: Io, dir: Io.Dir, name: []const u8, on: bool) void {
    switch_file.write(io, dir, name, on) catch |e| log.warn("could not write {s}: {t}", .{ name, e });
}

/// `pairing.json` is removed on start and stop, so a code from a daemon that is gone never shows.
fn removePairingFile(io: Io, dir: Io.Dir) void {
    pairing_file.remove(io, dir) catch |e| log.warn("could not remove {s}: {t}", .{ constants.pairing_name, e });
}

fn askToStay(io: Io, in_dir: Io.Dir) void {
    const unix_ms = Io.Clock.real.now(io).toMilliseconds();
    inbox.writeStay(io, in_dir, unix_ms, processId()) catch |e| {
        log.warn("could not ask it to stay: {t}", .{e});
        return;
    };
    log.info("asked it to stay", .{});
}

fn processId() u32 {
    return switch (builtin.os.tag) {
        .linux => @intCast(std.os.linux.getpid()),
        .windows => std.os.windows.GetCurrentProcessId(),
        else => @intCast(std.c.getpid()),
    };
}

test "a second lock on the same file is refused until the first is closed" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const first = (try acquireLock(io, tmp.dir)).?;
    try std.testing.expect(try acquireLock(io, tmp.dir) == null);
    first.close(io);
    const again = (try acquireLock(io, tmp.dir)).?;
    again.close(io);
}

const headers_queue =
    \\{"version":1,"paused":true,"jobs":[
    \\{"id":"a","owner":1,"args":[],"input":{"url":"u","had_headers":true},"temp":"t","state":"waiting"},
    \\{"id":"b","owner":1,"args":[],"input":{"path":"p"},"temp":"t","state":"waiting"}]}
;

test "a restart fails jobs that lost their headers and saves that" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = constants.queue_name, .data = headers_queue });
    var hub = Hub.init(gpa, false);
    defer hub.deinit();
    try loadQueue(io, tmp.dir, &hub);
    try std.testing.expect(hub.queue.paused);
    try std.testing.expectEqual(@import("Job.zig").State.failed, hub.queue.jobs.items[0].state);
    try std.testing.expect(hub.queue_dirty);
    saveChanged(io, tmp.dir, &hub);
    try std.testing.expect(!hub.queue_dirty);
    const saved = try tmp.dir.readFileAlloc(io, constants.queue_name, gpa, .limited(1 << 20));
    defer gpa.free(saved);
    try std.testing.expect(std.mem.indexOf(u8, saved, "\"error\":\"headers\"") != null);
}

test "a missing or broken queue.json starts empty, a broken one is kept aside" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var hub = Hub.init(gpa, false);
    defer hub.deinit();
    try loadQueue(io, tmp.dir, &hub);
    try std.testing.expect(hub.queue.isEmpty());
    try std.testing.expect(!hub.queue_dirty);
    try tmp.dir.writeFile(io, .{ .sub_path = constants.queue_name, .data = "{\"version\":" });
    try loadQueue(io, tmp.dir, &hub);
    try std.testing.expect(hub.queue.isEmpty());
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("{\"version\":", try tmp.dir.readFile(io, constants.queue_bad_name, &buf));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, constants.queue_name, .{}));
}

test "a queue.json with one bad job is copied aside and the good jobs load, one that can't be copied stops the start" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const text =
        \\{"version":1,"paused":true,"jobs":[{"id":"bad","state":"flying"},
        \\{"id":"ok","owner":1,"args":[],"input":{"path":"p"},"temp":"t","state":"waiting"}]}
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = constants.queue_name, .data = text });
    try tmp.dir.createDirPath(io, constants.queue_bad_name ++ "/inside");
    var hub = Hub.init(gpa, false);
    defer hub.deinit();
    if (loadQueue(io, tmp.dir, &hub)) |_| return error.TestUnexpectedResult else |_| {}
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings(text, try tmp.dir.readFile(io, constants.queue_name, &buf));

    try tmp.dir.deleteTree(io, constants.queue_bad_name);
    try loadQueue(io, tmp.dir, &hub);
    try std.testing.expect(hub.queue.paused);
    try std.testing.expectEqual(1, hub.queue.jobs.items.len);
    try std.testing.expectEqualStrings("ok", hub.queue.jobs.items[0].id);
    try std.testing.expectEqualStrings(text, try tmp.dir.readFile(io, constants.queue_bad_name, &buf));

    // Saved without the bad job, so the next start doesn't write over the copy again.
    saveChanged(io, tmp.dir, &hub);
    try tmp.dir.deleteFile(io, constants.queue_bad_name);
    try loadQueue(io, tmp.dir, &hub);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, constants.queue_bad_name, .{}));
}

test "a queue.json that can't be read is kept aside, one that can't be kept stops the start" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var hub = Hub.init(gpa, false);
    defer hub.deinit();
    // Reading a folder fails for root too, unlike a file without permissions.
    try tmp.dir.createDirPath(io, constants.queue_name ++ "/inside");
    try loadQueue(io, tmp.dir, &hub);
    try std.testing.expect(hub.queue.isEmpty());
    _ = try tmp.dir.statFile(io, constants.queue_bad_name ++ "/inside", .{});
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, constants.queue_name, .{}));

    try tmp.dir.writeFile(io, .{ .sub_path = constants.queue_name, .data = "{" });
    if (loadQueue(io, tmp.dir, &hub)) |_| return error.TestUnexpectedResult else |_| {}
    var buf: [8]u8 = undefined;
    try std.testing.expectEqualStrings("{", try tmp.dir.readFile(io, constants.queue_name, &buf));
}

test "files are written only when something changed" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var hub = Hub.init(gpa, false);
    defer hub.deinit();
    saveChanged(io, tmp.dir, &hub);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, constants.queue_name, .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, constants.devices_name, .{}));
    hub.queue_dirty = true;
    hub.devices_dirty = true;
    saveChanged(io, tmp.dir, &hub);
    _ = try tmp.dir.statFile(io, constants.queue_name, .{});
    _ = try tmp.dir.statFile(io, constants.devices_name, .{});
    try tmp.dir.deleteFile(io, constants.queue_name);
    saveChanged(io, tmp.dir, &hub);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, constants.queue_name, .{}));
}

test "after the machine slept the clients get time to touch their files" {
    const unix: i64 = 1_700_000_000_000;
    var checks: ClientChecks = .{};
    try std.testing.expect(checks.isDue(1000, unix));
    try std.testing.expect(!checks.isDue(1250, unix + 250));
    try std.testing.expect(checks.isDue(2000, unix + 1000));
    // An hour asleep, the awake clock stood still.
    const later = unix + 3_600_000;
    try std.testing.expect(!checks.isDue(3000, later));
    try std.testing.expect(!checks.isDue(17_999, later + 14_999));
    try std.testing.expect(checks.isDue(18_000, later + 15_000));
}

test "a claim is released once its client file goes stale" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "7", .data = "" });
    const mtime = (try tmp.dir.statFile(io, "7", .{})).mtime.toMilliseconds();
    var hub = Hub.init(gpa, false);
    defer hub.deinit();
    hub.queue = try Queue.parse(gpa,
        \\{"version":1,"jobs":[{"id":"a","owner":7,"args":[],"input":{"path":"p"},"temp":"t","state":"done","claimed":7}]}
    );
    checkClients(io, gpa, tmp.dir, &hub, mtime + 14_000);
    try std.testing.expectEqual(@as(?u32, 7), hub.queue.jobs.items[0].claimed);
    try std.testing.expect(!hub.queue_dirty);
    checkClients(io, gpa, tmp.dir, &hub, mtime + 15_000);
    try std.testing.expectEqual(@as(?u32, null), hub.queue.jobs.items[0].claimed);
    try std.testing.expect(hub.queue_dirty);
}
