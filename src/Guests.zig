//! The jobs hosts gave this machine, see "Jobs on devices" in doc/DESIGN.md. The connection tasks bring
//! offers, input and wishes, the main loop's `poll` renders one at a time and cleans up, on a farm farm.zig has
//! them rendered instead. This is also where `local` and the hosts agree on who gets to render next. Must not move once a listener uses it.

const std = @import("std");
const command = @import("command.zig");
const constants = @import("constants.zig");
const Guest = @import("Guest.zig");
const job_file = @import("job_file.zig");
const log = @import("log.zig");
const Machine = @import("Machine.zig");
const os_process = @import("os_process.zig");
const pausing = @import("pausing.zig");
const portable = @import("portable.zig");
const Render = @import("Render.zig");
const Session = @import("Session.zig");
const wire = @import("wire.zig");

const Guests = @This();
const Allocator = std.mem.Allocator;
const Io = std.Io;

gpa: Allocator,
io: Io,
work: Io.Dir,
work_path: [:0]u8,
mutex: Io.Mutex = .init,
/// Guarded by `mutex`, like everything below.
list: std.ArrayList(*Guest) = .empty,
local_busy: bool = false,
machine_pause: pausing.Mode = .off,
stopping: bool = false,
/// Set on a farm, change it with `setFarm`.
farm: ?Farm = null,
farm_memory: std.heap.ArenaAllocator.State = .init,
/// Counts what hosts should hear about.
changes: u64 = 0,
/// Whether this machine became busy or free since the last `poll`.
busy_changed: bool = false,

/// What a farm has to render with.
pub const Farm = struct {
    machines: []const Spot,
    /// It takes nothing new and gives back what no machine has yet.
    is_paused: bool,

    /// A machine that could take a host's job now, or has one.
    pub const Spot = struct {
        /// Ids of the farms on the way to it.
        via: []const []const u8 = &.{},
    };

    fn eql(a: Farm, b: Farm) bool {
        if (a.is_paused != b.is_paused or a.machines.len != b.machines.len) return false;
        for (a.machines, b.machines) |x, y| {
            if (x.via.len != y.via.len) return false;
            for (x.via, y.via) |p, q| if (!std.mem.eql(u8, p, q)) return false;
        }
        return true;
    }
};

/// Opens `work/` in the daemon folder and takes over the jobs the last daemon left there. An ffmpeg of it that
/// still runs is killed.
pub fn init(gpa: Allocator, io: Io, daemon_dir: Io.Dir) !Guests {
    try daemon_dir.createDirPath(io, constants.work_dir_name);
    var work = try daemon_dir.openDir(io, constants.work_dir_name, .{ .iterate = true });
    errdefer work.close(io);
    var g: Guests = .{ .gpa = gpa, .io = io, .work = work, .work_path = try work.realPathFileAlloc(io, ".", gpa) };
    errdefer gpa.free(g.work_path);
    try g.loadAll();
    return g;
}

/// Frees everything, the files stay. Call `stop` first, and only once no connection uses it.
pub fn deinit(g: *Guests) void {
    for (g.list.items) |guest| guest.destroy(g.gpa);
    g.list.deinit(g.gpa);
    g.farm_memory.promote(g.gpa).deinit();
    g.gpa.free(g.work_path);
    g.work.close(g.io);
    g.* = undefined;
}

/// Kills a running ffmpeg and takes no more jobs. The next start renders it again.
pub fn stop(g: *Guests) void {
    g.lock();
    defer g.unlock();
    g.stopping = true;
    for (g.list.items) |guest| {
        const render = guest.render orelse continue;
        kill(guest);
        render.destroy();
        guest.render = null;
        guest.pid = null;
        if (!guest.dropping) g.save(guest);
    }
}

/// This machine is a farm with a copy of `farm`, or none.
pub fn setFarm(g: *Guests, farm: ?Farm) Allocator.Error!void {
    g.lock();
    defer g.unlock();
    if (g.farm == null and farm == null) return;
    if (g.farm) |old| if (farm) |new| if (old.eql(new)) return;
    var arena: std.heap.ArenaAllocator = .init(g.gpa);
    errdefer arena.deinit();
    var copy = farm;
    if (copy) |*own| {
        const machines = try arena.allocator().alloc(Farm.Spot, own.machines.len);
        for (own.machines, machines) |from, *to| {
            const via = try arena.allocator().alloc([]const u8, from.via.len);
            for (from.via, via) |id, *copy_id| copy_id.* = try arena.allocator().dupe(u8, id);
            to.* = .{ .via = via };
        }
        own.machines = machines;
    }
    g.farm_memory.promote(g.gpa).deinit();
    g.farm_memory = arena.state;
    g.farm = copy;
}

/// Takes the news about the job `id` for its host. False when it isn't one a farm has, nobody else hears of it then.
pub fn note(g: *Guests, id: []const u8, status: job_file.Status) bool {
    g.lock();
    defer g.unlock();
    const guest = g.find(id) orelse return false;
    if (!guest.farmed) return false;
    if (status.progress) |text| {
        guest.progress_length = @min(text.len, guest.progress.len);
        @memcpy(guest.progress[0..guest.progress_length], text[0..guest.progress_length]);
        g.changed(guest);
    }
    if (status.state == .failed) g.failed(guest, status.error_text orelse constants.ffmpeg_error, status.log orelse "");
    return true;
}

/// It failed, where doesn't matter. Call with the lock held, like the next ones.
pub fn failed(g: *Guests, guest: *Guest, error_text: []const u8, log_text: []const u8) void {
    var arena: std.heap.ArenaAllocator = .init(g.gpa);
    defer arena.deinit();
    guest.fail(g.gpa, error_text, job_file.validUtf8(arena.allocator(), log_text) catch "");
    g.finished(guest, Io.Clock.real.now(g.io).toSeconds());
}

/// `local` wants to render: false while a job of a host is here. True keeps hosts out until `releaseLocal`.
pub fn claimLocal(g: *Guests) bool {
    g.lock();
    defer g.unlock();
    if (g.isTaken()) return false;
    g.local_busy = true;
    return true;
}

/// `local` is free again.
pub fn releaseLocal(g: *Guests) void {
    g.lock();
    defer g.unlock();
    g.local_busy = false;
}

/// Whether a job of a host takes up this machine.
pub fn isBusy(g: *Guests) bool {
    g.lock();
    defer g.unlock();
    return g.isTaken();
}

/// A farm only renders here itself what it had before it was one.
fn isTaken(g: *const Guests) bool {
    return if (g.farm == null) g.active() != null else g.anyRender();
}

/// Paused, this machine takes no jobs, and `on` also gives back what it has, with the next `poll`.
pub fn setPause(g: *Guests, mode: pausing.Mode) void {
    g.lock();
    defer g.unlock();
    g.machine_pause = mode;
}

/// What the hosts hear about whether this machine takes a job. `paused` is only true once nothing renders, until
/// then it's `busy`, which older hosts know too.
pub const Room = struct {
    busy: bool,
    paused: bool,
    /// How many jobs of that host fit, with the ones it has here already.
    slots: u32 = 1,
};

/// Whether there is room for a job of `host` right now, `host_id` is its install id in hex or empty.
pub fn room(g: *Guests, host: []const u8, host_id: []const u8) Room {
    g.lock();
    defer g.unlock();
    return g.roomNow(host, host_id);
}

fn roomNow(g: *const Guests, host: []const u8, host_id: []const u8) Room {
    if (g.farm) |farm| return g.farmRoom(farm, host, host_id);
    const is_rendering = g.local_busy or g.active() != null;
    return .{
        .busy = is_rendering or g.machine_pause != .off,
        .paused = g.machine_pause == .on or (g.machine_pause == .when_done and !is_rendering),
    };
}

fn farmRoom(g: *const Guests, farm: Farm, host: []const u8, host_id: []const u8) Room {
    // Through that host itself its job would go in a circle.
    var machines: usize = 0;
    for (farm.machines) |machine| machines += @intFromBool(!Machine.has(machine.via, host_id));
    var all: usize = 0;
    var of_host: usize = 0;
    for (g.list.items) |guest| {
        if (!guest.isActive()) continue;
        all += 1;
        of_host += @intFromBool(std.mem.eql(u8, guest.host, host));
    }
    const left = if (farm.is_paused) 0 else machines -| all;
    return .{ .busy = left == 0, .paused = farm.is_paused and all == 0, .slots = @intCast(of_host + left) };
}

/// Whether the daemon has to stay: a job is not finished, or its host is connected and may fetch it.
pub fn needsDaemon(g: *Guests) bool {
    g.lock();
    defer g.unlock();
    for (g.list.items) |guest| {
        if (guest.isActive() or guest.host_here) return true;
    }
    return false;
}

/// Gives every job that isn't finished back to its host, for after a restart.
pub fn giveBackAll(g: *Guests) void {
    g.lock();
    defer g.unlock();
    for (g.list.items) |guest| if (guest.isActive() and !guest.dropping) g.giveBack(guest);
}

/// The host connected or went away.
pub fn setHere(g: *Guests, host: []const u8, here: bool) void {
    g.lock();
    defer g.unlock();
    for (g.list.items) |guest| {
        if (!std.mem.eql(u8, guest.host, host)) continue;
        guest.host_here = here;
        guest.host_gone_ms = null;
    }
}

/// Takes a job, or returns the `error` it is refused with.
pub fn offer(g: *Guests, host: []const u8, host_id: []const u8, job: wire.Offer) ?[]const u8 {
    if (!wire.validId(job.id) or !wire.validExtension(job.input_ext) or !wire.validExtension(job.output_ext)) return constants.args_error;
    if (!portable.check(job.args)) return constants.args_error;
    g.lock();
    defer g.unlock();
    if (g.stopping or g.roomNow(host, host_id).busy or g.find(job.id) != null) return constants.busy_error;
    var known = job;
    if (known.via.len == 0 and host_id.len > 0) known.via = &.{host_id};
    g.add(host, known) catch |e| {
        log.warn("cannot take job {s} from {s}: {t}", .{ job.id, host, e });
        return constants.transfer_error;
    };
    log.info("job {s}: taken from {s}", .{ job.id, host });
    return null;
}

/// Writes a chunk of the input, returns how much is there now. Null when that job isn't waiting for one.
pub fn write(g: *Guests, host: []const u8, chunk: Session.Chunk) ?u64 {
    g.lock();
    defer g.unlock();
    const guest = g.uploadingOf(host, chunk.id) orelse return null;
    const in = &guest.incoming.?;
    in.write(g.io, chunk.offset, chunk.data) catch |e| {
        g.failTransfer(guest, e);
        return null;
    };
    return in.received;
}

/// The input is complete when its hash is right.
pub fn endInput(g: *Guests, host: []const u8, end: wire.End) void {
    g.lock();
    defer g.unlock();
    const guest = g.uploadingOf(host, end.id) orelse return;
    guest.incoming.?.finish(g.io, end.hash) catch |e| return g.failTransfer(guest, e);
    guest.incoming.?.deinit();
    guest.incoming = null;
    guest.state = .ready;
    g.save(guest);
    g.changed(guest);
}

/// Pauses or resumes the job once it renders.
pub fn pause(g: *Guests, host: []const u8, wish: wire.Pause) void {
    g.lock();
    defer g.unlock();
    const guest = g.findOf(host, wish.id) orelse return;
    guest.want_paused = wish.paused;
}

/// The host doesn't want the job any more, `poll` deletes it. Unknown ones are gone already.
pub fn drop(g: *Guests, host: []const u8, id: []const u8) void {
    g.lock();
    defer g.unlock();
    if (g.findOf(host, id)) |guest| guest.dropping = true;
}

/// Drops every job of the host.
pub fn dropAll(g: *Guests, host: []const u8) void {
    g.lock();
    defer g.unlock();
    for (g.list.items) |guest| {
        if (std.mem.eql(u8, guest.host, host)) guest.dropping = true;
    }
}

/// The host `name` is called `to` now, its jobs stay its own.
pub fn rename(g: *Guests, name: []const u8, to: []const u8) void {
    g.lock();
    defer g.unlock();
    for (g.list.items) |guest| {
        if (!std.mem.eql(u8, guest.host, name)) continue;
        guest.setHost(g.gpa, to) catch |e| {
            log.err("job {s}: {t}", .{ guest.offer.id, e });
            continue;
        };
        // An upload has no `job.json` yet.
        if (guest.state != .uploading and !guest.dropping) g.save(guest);
    }
}

/// Whether the host has the job `id` here.
pub fn has(g: *Guests, host: []const u8, id: []const u8) bool {
    g.lock();
    defer g.unlock();
    return g.findOf(host, id) != null;
}

/// Path and size of a finished output, null when there is none. The caller frees the path.
pub fn outputOf(g: *Guests, gpa: Allocator, host: []const u8, id: []const u8) Allocator.Error!?struct { path: []u8, size: u64 } {
    g.lock();
    defer g.unlock();
    const guest = g.findOf(host, id) orelse return null;
    if (guest.state != .done) return null;
    return .{ .path = try gpa.dupe(u8, guest.output), .size = guest.size };
}

/// The output of a finished job can't be read any more.
pub fn failOutput(g: *Guests, host: []const u8, id: []const u8) void {
    g.lock();
    defer g.unlock();
    const guest = g.findOf(host, id) orelse return;
    if (guest.state != .done) return;
    log.warn("job {s} of {s}: cannot read its output", .{ id, host });
    guest.fail(g.gpa, constants.transfer_error, "the device cannot read the output");
    g.save(guest);
    g.changed(guest);
}

/// The next `wire.Report` of the host's jobs that changed after `seen.*`, oldest change first, and moves
/// `seen` on. Null when it knows everything. The caller frees the text.
pub fn nextReport(g: *Guests, gpa: Allocator, host: []const u8, seen: *u64) Allocator.Error!?[]u8 {
    g.lock();
    defer g.unlock();
    var oldest: ?*Guest = null;
    for (g.list.items) |guest| {
        if (guest.dropping or guest.changed_at <= seen.* or !std.mem.eql(u8, guest.host, host)) continue;
        if (oldest == null or guest.changed_at < oldest.?.changed_at) oldest = guest;
    }
    const guest = oldest orelse return null;
    const text = try wire.render(gpa, guest.report());
    seen.* = guest.changed_at;
    // If this one gets lost with the connection, the next one doesn't list the job.
    if (guest.returning) guest.dropping = true;
    return text;
}

/// Call every tick: starts, pauses and finishes renders and deletes what nobody needs. True when this machine
/// became busy or free since the last call.
pub fn poll(g: *Guests, now_ms: i64, unix_s: i64) bool {
    g.lock();
    defer g.unlock();
    var i: usize = 0;
    while (i < g.list.items.len) {
        const guest = g.list.items[i];
        expire(guest, now_ms, unix_s);
        const is_here = g.farm == null or guest.render != null;
        if (g.machine_pause == .on and is_here and guest.isActive() and !guest.dropping) g.giveBack(guest);
        // Its host finds out when it's back.
        if (guest.returning and !guest.host_here) guest.dropping = true;
        if (guest.farmed) {
            // farm.zig takes it out of the queue first.
        } else if (guest.dropping) {
            if (g.remove(guest)) {
                _ = g.list.swapRemove(i);
                continue;
            }
        } else if (guest.returning) {
            if (guest.render != null) kill(guest);
        } else if (guest.render != null) {
            g.follow(guest, unix_s);
        } else if (guest.state == .ready and guest.had_headers and guest.offer.headers.len == 0 and g.farm == null) {
            // A device of the farm this was had them, only the host still does.
            g.giveBack(guest);
        } else if (guest.state == .ready and g.farm == null and !g.local_busy and !g.stopping and !g.anyRender()) {
            g.start(guest, unix_s);
        }
        i += 1;
    }
    defer g.busy_changed = false;
    return g.busy_changed;
}

/// Its host puts it back in line.
pub fn giveBack(g: *Guests, guest: *Guest) void {
    log.info("job {s}: given back to {s}", .{ guest.offer.id, guest.host });
    guest.returning = true;
    g.busy_changed = true;
    g.changed(guest);
}

/// Without its host, an input that stays incomplete or a paused render would keep this machine busy forever.
/// The host gave the job back by then.
fn expire(guest: *Guest, now_ms: i64, unix_s: i64) void {
    if (guest.dropping) return;
    if (guest.finished) |at| {
        if (unix_s - at < constants.guest_keep_s) return;
        log.info("job {s} of {s}: never fetched, deleted", .{ guest.offer.id, guest.host });
        guest.dropping = true;
        return;
    }
    if (guest.host_here) return;
    const gone_ms = guest.host_gone_ms orelse {
        guest.host_gone_ms = now_ms;
        return;
    };
    if (guest.state != .uploading and !guest.want_paused) return;
    if (now_ms - gone_ms < @as(i64, guest.offer.grace_s) * std.time.ms_per_s) return;
    log.info("job {s}: {s} is gone, dropped", .{ guest.offer.id, guest.host });
    guest.dropping = true;
}

/// Kills its ffmpeg, and once that ended deletes everything. True when it is gone and freed.
fn remove(g: *Guests, guest: *Guest) bool {
    if (guest.render) |render| {
        if (!render.isDone()) {
            kill(guest);
            return false;
        }
        render.destroy();
        guest.render = null;
    }
    g.work.deleteTree(g.io, guest.offer.id) catch |e| {
        log.warn("cannot delete the files of job {s}: {t}", .{ guest.offer.id, e });
    };
    log.info("job {s} of {s}: deleted", .{ guest.offer.id, guest.host });
    g.busy_changed = true;
    guest.destroy(g.gpa);
    return true;
}

fn kill(guest: *Guest) void {
    const render = guest.render.?;
    _ = render.act(.kill) catch |e| log.warn("cannot kill ffmpeg {d}: {t}", .{ render.pid, e });
}

fn start(g: *Guests, guest: *Guest, unix_s: i64) void {
    var arena: std.heap.ArenaAllocator = .init(g.gpa);
    defer arena.deinit();
    g.startIn(arena.allocator(), guest) catch |e| {
        log.warn("job {s}: cannot start ffmpeg: {t}", .{ guest.offer.id, e });
        const text = std.fmt.allocPrint(arena.allocator(), "cannot start ffmpeg: {t}", .{e}) catch "cannot start ffmpeg";
        guest.fail(g.gpa, constants.spawn_error, text);
        g.finished(guest, unix_s);
        return;
    };
    guest.state = .rendering;
    guest.pid = guest.render.?.pid;
    log.info("job {s} of {s}: rendering, ffmpeg {d}", .{ guest.offer.id, guest.host, guest.render.?.pid });
    g.save(guest);
    g.changed(guest);
}

fn startIn(g: *Guests, arena: Allocator, guest: *Guest) !void {
    // Left by a render that a restart interrupted, ffmpeg would ask before writing over it.
    Io.Dir.cwd().deleteFile(g.io, guest.output) catch |e| if (e != error.FileNotFound) return e;
    const argv = try command.fillAll(arena, guest.offer.args, .{
        .input = guest.input,
        .output = guest.output,
        .headers = try command.joinHeaders(arena, guest.offer.headers),
    });
    guest.render = try Render.start(g.gpa, g.io, argv, guest.dir);
}

fn follow(g: *Guests, guest: *Guest, unix_s: i64) void {
    const render = guest.render.?;
    if (guest.want_paused != render.paused) {
        const acted = render.act(if (guest.want_paused) .pause else .@"resume") catch |e| failed: {
            log.warn("job {s}: cannot pause or resume ffmpeg: {t}", .{ guest.offer.id, e });
            break :failed false;
        };
        if (acted) {
            log.info("job {s} of {s}: {s}", .{ guest.offer.id, guest.host, if (guest.want_paused) "paused" else "resumed" });
            g.changed(guest);
        }
    }
    const ended = render.isDone();
    if (render.takeProgress(&guest.progress)) |block| {
        guest.progress_length = block.len;
        g.changed(guest);
    }
    if (ended) g.finish(guest, unix_s);
}

fn finish(g: *Guests, guest: *Guest, unix_s: i64) void {
    const render = guest.render.?;
    render.wait();
    const ok = switch (render.outcome) {
        .term => |term| term.success(),
        .lost => false,
    };
    const size: ?u64 = if (Io.Dir.cwd().statFile(g.io, guest.output, .{})) |info| info.size else |_| null;
    if (ok and size != null) {
        g.done(guest, size.?);
    } else {
        switch (render.outcome) {
            .term => |term| log.warn("job {s} of {s}: failed, ffmpeg {f}", .{ guest.offer.id, guest.host, term }),
            .lost => |e| log.warn("job {s} of {s}: failed, cannot wait for ffmpeg: {t}", .{ guest.offer.id, guest.host, e }),
        }
        var arena: std.heap.ArenaAllocator = .init(g.gpa);
        defer arena.deinit();
        guest.fail(g.gpa, constants.ffmpeg_error, job_file.validUtf8(arena.allocator(), render.tail.text()) catch "");
    }
    render.destroy();
    guest.render = null;
    guest.pid = null;
    g.finished(guest, unix_s);
}

/// Its output is there, `size` bytes.
pub fn done(g: *Guests, guest: *Guest, size: u64) void {
    guest.state = .done;
    guest.size = size;
    log.info("job {s} of {s}: done", .{ guest.offer.id, guest.host });
    // Only the output is of use now.
    if (guest.offer.url == null) Io.Dir.cwd().deleteFile(g.io, guest.input) catch |e| log.warn("cannot delete {s}: {t}", .{ guest.input, e });
}

fn failTransfer(g: *Guests, guest: *Guest, e: anyerror) void {
    log.warn("job {s}: cannot receive its input: {t}", .{ guest.offer.id, e });
    var buffer: [128]u8 = undefined;
    guest.fail(g.gpa, constants.transfer_error, std.fmt.bufPrint(&buffer, "the device cannot receive the input: {t}", .{e}) catch "");
    g.finished(guest, Io.Clock.real.now(g.io).toSeconds());
}

/// It is `done` or `failed` now.
pub fn finished(g: *Guests, guest: *Guest, unix_s: i64) void {
    guest.finished = unix_s;
    g.busy_changed = true;
    g.save(guest);
    g.changed(guest);
}

/// Its host should hear about it.
pub fn changed(g: *Guests, guest: *Guest) void {
    g.changes += 1;
    guest.changed_at = g.changes;
}

fn add(g: *Guests, host: []const u8, job: wire.Offer) !void {
    // A folder without a job in the list is a leftover.
    try g.work.deleteTree(g.io, job.id);
    try g.work.createDirPath(g.io, job.id);
    errdefer g.work.deleteTree(g.io, job.id) catch {};
    try g.list.ensureUnusedCapacity(g.gpa, 1);
    const guest = try Guest.create(g.gpa, g.work_path, host, job);
    g.list.appendAssumeCapacity(guest);
    if (guest.state == .ready) g.save(guest);
    g.busy_changed = true;
    g.changed(guest);
}

fn loadAll(g: *Guests) !void {
    errdefer {
        for (g.list.items) |guest| guest.destroy(g.gpa);
        g.list.deinit(g.gpa);
    }
    var names: std.heap.ArenaAllocator = .init(g.gpa);
    defer names.deinit();
    var found: std.ArrayList([]const u8) = .empty;
    var it = g.work.iterate();
    while (try it.next(g.io)) |entry| try found.append(names.allocator(), try names.allocator().dupe(u8, entry.name));
    for (found.items) |name| {
        try g.list.ensureUnusedCapacity(g.gpa, 1);
        const guest = Guest.load(g.gpa, g.io, g.work, g.work_path, name) catch |e| {
            log.info("job {s} in {s} is of no use, deleted: {t}", .{ name, constants.work_dir_name, e });
            g.work.deleteTree(g.io, name) catch |de| log.warn("cannot delete it: {t}", .{de});
            continue;
        };
        g.list.appendAssumeCapacity(guest);
        g.changed(guest);
        const pid = guest.pid orelse continue;
        guest.pid = null;
        if (!os_process.isRunning(g.io, pid, constants.default_ffmpeg)) continue;
        log.info("job {s}: its ffmpeg {d} still runs, killing it", .{ name, pid });
        os_process.killOrphan(g.io, pid, constants.default_ffmpeg);
    }
}

pub fn save(g: *Guests, guest: *const Guest) void {
    guest.save(g.gpa, g.io) catch |e| log.warn("cannot save job {s}: {t}", .{ guest.offer.id, e });
}

fn active(g: *const Guests) ?*Guest {
    for (g.list.items) |guest| {
        if (guest.isActive()) return guest;
    }
    return null;
}

fn anyRender(g: *const Guests) bool {
    for (g.list.items) |guest| {
        if (guest.render != null) return true;
    }
    return false;
}

fn find(g: *const Guests, id: []const u8) ?*Guest {
    for (g.list.items) |guest| {
        if (std.mem.eql(u8, guest.offer.id, id)) return guest;
    }
    return null;
}

fn findOf(g: *const Guests, host: []const u8, id: []const u8) ?*Guest {
    const guest = g.find(id) orelse return null;
    return if (std.mem.eql(u8, guest.host, host)) guest else null;
}

fn uploadingOf(g: *const Guests, host: []const u8, id: []const u8) ?*Guest {
    const guest = g.findOf(host, id) orelse return null;
    return if (guest.state == .uploading and !guest.dropping and !guest.returning) guest else null;
}

pub fn lock(g: *Guests) void {
    g.mutex.lockUncancelable(g.io);
}

pub fn unlock(g: *Guests) void {
    g.mutex.unlock(g.io);
}

const test_args = [_][]const u8{ "/opt/ffmpeg", "-i", "{input}", "{output}" };

fn testOffer(id: []const u8) wire.Offer {
    return .{ .id = id, .args = &test_args, .size = 2, .input_ext = ".mkv", .output_ext = ".mkv", .grace_s = 10 };
}

fn endOf(id: []const u8, data: []const u8, buffer: *[64]u8) wire.End {
    var hash: [32]u8 = undefined;
    var hasher: std.crypto.hash.Blake3 = .init(.{});
    hasher.update(data);
    hasher.final(&hash);
    buffer.* = std.fmt.bytesToHex(hash, .lower);
    return .{ .id = id, .hash = buffer };
}

const TestWork = struct {
    tmp: std.testing.TmpDir,
    guests: Guests,

    fn init(w: *TestWork) !void {
        w.tmp = std.testing.tmpDir(.{});
        errdefer w.tmp.cleanup();
        w.guests = try .init(std.testing.allocator, std.testing.io, w.tmp.dir);
    }

    fn deinit(w: *TestWork) void {
        w.guests.stop();
        w.guests.deinit();
        w.tmp.cleanup();
    }

    /// The daemon again on the same folder.
    fn restart(w: *TestWork) !void {
        w.guests.stop();
        w.guests.deinit();
        w.guests = try .init(std.testing.allocator, std.testing.io, w.tmp.dir);
    }

    fn exists(w: *TestWork, path: []const u8) bool {
        _ = w.guests.work.statFile(std.testing.io, path, .{}) catch return false;
        return true;
    }
};

test "one job at a time, from one host or local, and only its host can touch it" {
    var w: TestWork = undefined;
    try w.init();
    defer w.deinit();
    const g = &w.guests;
    try std.testing.expect(g.claimLocal());
    try std.testing.expectEqualStrings(constants.busy_error, g.offer("a", "a", testOffer("1")).?);
    g.releaseLocal();
    try std.testing.expectEqual(null, g.offer("a", "a", testOffer("1")));
    try std.testing.expect(g.isBusy());
    try std.testing.expect(!g.claimLocal());
    try std.testing.expectEqualStrings(constants.busy_error, g.offer("b", "b", testOffer("2")).?);
    try std.testing.expectEqual(null, g.write("b", .{ .id = "1", .offset = 0, .data = "x" }));
    g.drop("b", "1");
    _ = g.poll(0, 0);
    try std.testing.expect(g.has("a", "1"));
    try std.testing.expectEqual(1, g.write("a", .{ .id = "1", .offset = 0, .data = "x" }).?);
    g.drop("a", "1");
    try std.testing.expect(g.poll(0, 0));
    try std.testing.expect(!g.has("a", "1"));
    try std.testing.expect(!w.exists("1"));
    try std.testing.expect(g.claimLocal());
}

fn expectReport(g: *Guests, host: []const u8, seen: *u64, part: []const u8) !void {
    const gpa = std.testing.allocator;
    const text = (try g.nextReport(gpa, host, seen)).?;
    defer gpa.free(text);
    errdefer std.debug.print("{s}\n", .{text});
    try std.testing.expect(std.mem.find(u8, text, part) != null);
}

test "a farm takes as many jobs as it has machines, those behind a host don't count for it" {
    var w: TestWork = undefined;
    try w.init();
    defer w.deinit();
    const g = &w.guests;
    const machines = [_]Farm.Spot{ .{ .via = &.{ "x", "a" } }, .{}, .{ .via = &.{"x"} } };
    try g.setFarm(.{ .machines = &machines, .is_paused = false });
    try std.testing.expectEqual(Room{ .busy = false, .paused = false, .slots = 2 }, g.room("a", "a"));
    try std.testing.expectEqual(Room{ .busy = false, .paused = false, .slots = 3 }, g.room("b", "b"));
    try std.testing.expectEqual(null, g.offer("b", "b", testOffer("1")));
    try std.testing.expectEqualStrings("b", g.list.items[0].offer.via[0]);
    try std.testing.expectEqual(Room{ .busy = false, .paused = false, .slots = 1 }, g.room("a", "a"));
    try std.testing.expectEqual(Room{ .busy = false, .paused = false, .slots = 3 }, g.room("b", "b"));
    try std.testing.expectEqual(null, g.offer("a", "a", testOffer("2")));
    try std.testing.expectEqualStrings(constants.busy_error, g.offer("a", "a", testOffer("3")).?);
    try std.testing.expectEqual(null, g.offer("b", "b", testOffer("3")));
    try std.testing.expectEqual(Room{ .busy = true, .paused = false, .slots = 2 }, g.room("b", "b"));
    // None of them is rendered here.
    try std.testing.expect(!g.isBusy() and g.claimLocal());
    try g.setFarm(.{ .machines = &machines, .is_paused = true });
    try std.testing.expectEqual(Room{ .busy = true, .paused = false, .slots = 2 }, g.room("b", "b"));
    g.drop("a", "2");
    g.drop("b", "1");
    g.drop("b", "3");
    _ = g.poll(0, 0);
    try std.testing.expectEqual(Room{ .busy = true, .paused = true, .slots = 0 }, g.room("b", "b"));
}

test "a paused machine takes nothing and gives its job back, when done it keeps the one it has" {
    var w: TestWork = undefined;
    try w.init();
    defer w.deinit();
    const g = &w.guests;
    var seen: u64 = 0;
    try std.testing.expectEqual(Room{ .busy = false, .paused = false }, g.room("a", "a"));
    try std.testing.expectEqual(null, g.offer("a", "a", testOffer("1")));
    g.setHere("a", true);
    try expectReport(g, "a", &seen, "uploading");

    g.setPause(.when_done);
    _ = g.poll(0, 0);
    try std.testing.expectEqual(Room{ .busy = true, .paused = false }, g.room("a", "a"));
    try std.testing.expectEqual(1, g.write("a", .{ .id = "1", .offset = 0, .data = "x" }).?);

    g.setPause(.on);
    try std.testing.expect(g.poll(0, 0));
    try std.testing.expectEqual(Room{ .busy = true, .paused = true }, g.room("a", "a"));
    try std.testing.expectEqual(null, g.write("a", .{ .id = "1", .offset = 1, .data = "y" }));
    // It stays until its host was told.
    _ = g.poll(0, 0);
    try std.testing.expect(g.has("a", "1"));
    try expectReport(g, "a", &seen, "\"state\":\"refused\",\"bytes\":0,\"error\":\"busy\"");
    _ = g.poll(0, 0);
    try std.testing.expect(!g.has("a", "1"));
    try std.testing.expectEqualStrings(constants.busy_error, g.offer("a", "a", testOffer("2")).?);

    g.setPause(.off);
    try std.testing.expectEqual(null, g.offer("a", "a", testOffer("2")));
    g.setHere("a", false);
    g.setPause(.on);
    _ = g.poll(0, 0);
    try std.testing.expect(!g.has("a", "2"));
}

test "offers that name other files, odd ids or odd extensions are refused" {
    var w: TestWork = undefined;
    try w.init();
    defer w.deinit();
    var bad = testOffer("../x");
    try std.testing.expectEqualStrings(constants.args_error, w.guests.offer("a", "a", bad).?);
    bad = testOffer("1");
    bad.output_ext = "/../../x";
    try std.testing.expectEqualStrings(constants.args_error, w.guests.offer("a", "a", bad).?);
    bad = testOffer("1");
    bad.args = &.{ "ffmpeg", "-i", "/etc/passwd", "{output}" };
    try std.testing.expectEqualStrings(constants.args_error, w.guests.offer("a", "a", bad).?);
    try std.testing.expect(!w.guests.isBusy());
}

test "a wrong hash fails the job and frees the machine" {
    const gpa = std.testing.allocator;
    var w: TestWork = undefined;
    try w.init();
    defer w.deinit();
    const g = &w.guests;
    try std.testing.expectEqual(null, g.offer("a", "a", testOffer("1")));
    _ = g.write("a", .{ .id = "1", .offset = 0, .data = "ab" });
    var buffer: [64]u8 = undefined;
    g.endInput("a", endOf("1", "xy", &buffer));
    try std.testing.expect(!g.isBusy());
    var seen: u64 = 0;
    const text = (try g.nextReport(gpa, "a", &seen)).?;
    defer gpa.free(text);
    try std.testing.expect(std.mem.find(u8, text, "\"state\":\"failed\",\"bytes\":0,\"error\":\"transfer\"") != null);
    try std.testing.expectEqual(null, try g.nextReport(gpa, "a", &seen));
}

test "an upload whose host is gone for its grace is dropped, a returning host stops the clock" {
    var w: TestWork = undefined;
    try w.init();
    defer w.deinit();
    const g = &w.guests;
    try std.testing.expectEqual(null, g.offer("a", "a", testOffer("1")));
    _ = g.poll(0, 0);
    _ = g.poll(1_000_000, 0);
    try std.testing.expect(g.isBusy());
    g.setHere("a", false);
    _ = g.poll(1_000_000, 0);
    _ = g.poll(1_009_999, 0);
    try std.testing.expect(g.isBusy());
    g.setHere("a", true);
    _ = g.poll(1_020_000, 0);
    g.setHere("a", false);
    _ = g.poll(1_020_000, 0);
    try std.testing.expect(g.isBusy());
    _ = g.poll(1_030_000, 0);
    try std.testing.expect(!g.isBusy());
}

test "a restart keeps a job with its whole input, not half of one or one that lost its headers" {
    const io = std.testing.io;
    var w: TestWork = undefined;
    try w.init();
    defer w.deinit();
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqual(null, w.guests.offer("a", "a", testOffer("whole")));
    _ = w.guests.write("a", .{ .id = "whole", .offset = 0, .data = "ab" });
    w.guests.endInput("a", endOf("whole", "ab", &buffer));
    try w.restart();
    try std.testing.expect(w.guests.has("a", "whole"));
    try std.testing.expect(w.guests.isBusy());
    try std.testing.expect(w.exists("whole/input.mkv"));
    w.guests.drop("a", "whole");
    _ = w.guests.poll(0, 0);

    try std.testing.expectEqual(null, w.guests.offer("a", "a", testOffer("half")));
    _ = w.guests.write("a", .{ .id = "half", .offset = 0, .data = "a" });
    try w.restart();
    try std.testing.expect(!w.guests.has("a", "half"));
    try std.testing.expect(!w.exists("half"));

    var url = testOffer("url");
    url.size = null;
    url.url = "https://x/v";
    url.headers = &.{"Cookie: secret"};
    try std.testing.expectEqual(null, w.guests.offer("a", "a", url));
    var file_buffer: [4096]u8 = undefined;
    const saved = try w.guests.work.readFile(io, "url/job.json", &file_buffer);
    try std.testing.expect(std.mem.find(u8, saved, "secret") == null);
    try std.testing.expect(std.mem.find(u8, saved, "https://x/v") != null);
    try w.restart();
    try std.testing.expect(!w.guests.has("a", "url"));
}

test "after a restart jobs can be given back instead, finished ones stay" {
    var w: TestWork = undefined;
    try w.init();
    defer w.deinit();
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqual(null, w.guests.offer("a", "a", testOffer("1")));
    _ = w.guests.write("a", .{ .id = "1", .offset = 0, .data = "ab" });
    w.guests.endInput("a", endOf("1", "ab", &buffer));
    w.guests.list.items[0].want_paused = true;
    try w.restart();
    w.guests.giveBackAll();
    try std.testing.expect(!w.guests.isBusy());
    _ = w.guests.poll(0, 0);
    try std.testing.expect(!w.guests.has("a", "1"));

    try std.testing.expectEqual(null, w.guests.offer("a", "a", testOffer("2")));
    _ = w.guests.write("a", .{ .id = "2", .offset = 1, .data = "a" });
    try w.restart();
    w.guests.giveBackAll();
    _ = w.guests.poll(0, 0);
    try std.testing.expect(w.guests.has("a", "2"));
}

test "a renamed host keeps its jobs, also after a restart" {
    var w: TestWork = undefined;
    try w.init();
    defer w.deinit();
    try std.testing.expectEqual(null, w.guests.offer("a", "a", testOffer("1")));
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqual(2, w.guests.write("a", .{ .id = "1", .offset = 0, .data = "in" }).?);
    w.guests.endInput("a", endOf("1", "in", &buffer));
    w.guests.rename("b", "c");
    try std.testing.expect(w.guests.has("a", "1"));
    w.guests.rename("a", "desktop");
    try std.testing.expect(!w.guests.has("a", "1") and w.guests.has("desktop", "1"));
    try w.restart();
    try std.testing.expect(w.guests.has("desktop", "1"));
}

test "a finished job nobody fetches is deleted after 7 days" {
    var w: TestWork = undefined;
    try w.init();
    defer w.deinit();
    const g = &w.guests;
    try std.testing.expectEqual(null, g.offer("a", "a", testOffer("1")));
    // Out of place, so it fails.
    _ = g.write("a", .{ .id = "1", .offset = 1, .data = "a" });
    const at = g.list.items[0].finished.?;
    _ = g.poll(0, at + constants.guest_keep_s - 1);
    try std.testing.expect(g.has("a", "1"));
    try w.restart();
    try std.testing.expect(w.guests.has("a", "1"));
    _ = w.guests.poll(0, at + constants.guest_keep_s);
    try std.testing.expect(!w.guests.has("a", "1"));
}
