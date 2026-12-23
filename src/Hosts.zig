//! The device's side of sessions: the hosts connected right now, the status they all get, and the messages
//! about their jobs, which `Guests` keeps. The listener's connection tasks `serve` them, the main loop publishes
//! the status and unpairs.
//! Must not move while the listener runs.

const std = @import("std");
const Capabilities = @import("Capabilities.zig");
const constants = @import("constants.zig");
const device_status = @import("device_status.zig");
const Guests = @import("Guests.zig");
const keys = @import("keys.zig");
const log = @import("log.zig");
const Outgoing = @import("Outgoing.zig");
const Session = @import("Session.zig");
const wire = @import("wire.zig");

const Hosts = @This();
const Allocator = std.mem.Allocator;
const Io = std.Io;

gpa: Allocator,
io: Io,
keys_dir: Io.Dir,
guests: *Guests,
mutex: Io.Mutex = .init,
/// Guarded by `mutex`, like everything up to `generation`.
list: std.ArrayList(*Host) = .empty,
workers: []Worker = &.{},
is_farm: bool = false,
/// Counts what was published, 0 is nothing yet.
generation: u32 = 0,
/// Set when a host unpaired and its key was deleted here.
keys_changed: std.atomic.Value(bool) = .init(false),

/// One machine that can render a host's job: this one, on a farm those it hands jobs to.
pub const Worker = struct {
    name: []const u8,
    caps: Capabilities,
};

/// How often a new connection looks whether the old one of the same host ended.
const replace_check_ms = 20;

/// One connected host, lives in `serve`'s frame.
const Host = struct {
    hosts: *Hosts,
    peer: *const keys.Found,
    session: *Session,
    leaving: std.atomic.Value(bool) = .init(false),
    /// Its new name once it was renamed, guarded by `Hosts.mutex`. The session ends then, and the next one uses it.
    renamed_buffer: [constants.name_max_bytes]u8 = undefined,
    renamed_length: usize = 0,
    /// Only `tick` uses these four.
    sent_generation: u32 = 0,
    sent_room: ?Guests.Room = null,
    seen_changes: u64 = 0,
    listed: bool = false,
    mutex: Io.Mutex = .init,
    /// Outputs the host fetches, one after the other, kept until it drops the job. Guarded by `mutex`, like `dropping`.
    outgoing: std.ArrayList(Outgoing) = .empty,
    /// Jobs whose end the host waits to hear about.
    dropping: std.ArrayList([]u8) = .empty,

    fn deinit(host: *Host) void {
        for (host.outgoing.items) |*out| out.deinit();
        host.outgoing.deinit(host.hosts.gpa);
        for (host.dropping.items) |id| host.hosts.gpa.free(id);
        host.dropping.deinit(host.hosts.gpa);
    }

    fn name(host: *const Host) []const u8 {
        return host.peer.name();
    }

    /// Call with `Hosts.mutex` held.
    fn renamed(host: *const Host) ?[]const u8 {
        return if (host.renamed_length > 0) host.renamed_buffer[0..host.renamed_length] else null;
    }

    pub fn handle(host: *Host, session: *Session, message: Session.Message) !void {
        const hosts = host.hosts;
        switch (message) {
            .status, .rtt_ms => {},
            .unpair => {
                if (try keys.removeIfSame(hosts.io, hosts.keys_dir, host.name(), host.peer.psk)) log.info("host {s} unpaired", .{host.name()});
                hosts.guests.dropAll(host.name());
                hosts.keys_changed.store(true, .release);
                return error.Unpaired;
            },
            .chunk => |chunk| if (hosts.guests.write(host.name(), chunk)) |bytes| {
                try session.sendJob(.received, wire.Offset{ .id = chunk.id, .bytes = bytes });
            },
            .job => |job| {
                var arena: std.heap.ArenaAllocator = .init(hosts.gpa);
                defer arena.deinit();
                try host.handleJob(session, arena.allocator(), job.kind, job.body);
            },
        }
    }

    fn handleJob(host: *Host, session: *Session, arena: Allocator, kind: wire.Kind, body: []const u8) !void {
        const guests = host.hosts.guests;
        switch (kind) {
            .offer => {
                const offer = try wire.parse(wire.Offer, arena, body);
                const refusal = guests.offer(host.name(), offer) orelse return;
                try session.sendJob(.report, wire.Report{ .id = offer.id, .state = .refused, .@"error" = refusal });
            },
            .drop => {
                const id = (try wire.parse(wire.Named, arena, body)).id;
                guests.drop(host.name(), id);
                try host.noteDrop(id);
            },
            .pause => guests.pause(host.name(), try wire.parse(wire.Pause, arena, body)),
            .fetch => {
                const wish = try wire.parse(wire.Offset, arena, body);
                const output = try guests.outputOf(arena, host.name(), wish.id) orelse return;
                try host.sendFile(try .init(host.hosts.gpa, wish.id, output.path, output.size, wish.bytes));
                session.wakePump();
            },
            .received => {
                const news = try wire.parse(wire.Offset, arena, body);
                try host.confirm(news);
                session.wakePump();
            },
            .end => guests.endInput(host.name(), try wire.parse(wire.End, arena, body)),
            // Those only go to hosts.
            .report, .listed, .dropped => return error.BadMessage,
        }
    }

    pub fn tick(host: *Host, session: *Session) !void {
        if (host.leaving.load(.acquire)) return session.sendUnpair();
        const hosts = host.hosts;
        if (try hosts.nextStatus(host)) |text| {
            defer hosts.gpa.free(text);
            try session.sendStatus(text);
        }
        while (try hosts.guests.nextReport(hosts.gpa, host.name(), &host.seen_changes)) |text| {
            defer hosts.gpa.free(text);
            try session.sendJobText(.report, text);
        }
        if (!host.listed) try session.sendJobText(.listed, "");
        host.listed = true;
        while (try host.takeDropped()) |id| {
            defer hosts.gpa.free(id);
            try session.sendJob(.dropped, wire.Named{ .id = id });
        }
    }

    pub fn pump(host: *Host, session: *Session) !void {
        return Outgoing.pump(host, &host.mutex, session);
    }

    pub fn outgoingFile(host: *Host) ?*Outgoing {
        for (host.outgoing.items) |*out| if (!out.ended) return out;
        return null;
    }

    fn findOutgoing(host: *const Host, id: []const u8) ?usize {
        for (host.outgoing.items, 0..) |*out, i| if (std.mem.eql(u8, out.jobId(), id)) return i;
        return null;
    }

    fn removeOutgoing(host: *Host, index: usize) void {
        var out = host.outgoing.orderedRemove(index);
        out.deinit();
    }

    /// The output can't be read, so the job failed after all.
    pub fn readFailed(host: *Host) void {
        const out = host.outgoingFile().?;
        host.hosts.guests.failOutput(host.name(), out.jobId());
        host.removeOutgoing(host.findOutgoing(out.jobId()).?);
    }

    /// Takes over `file`, also when it fails.
    fn sendFile(host: *Host, file: Outgoing) !void {
        var out = file;
        errdefer out.deinit();
        try host.mutex.lock(host.hosts.io);
        defer host.mutex.unlock(host.hosts.io);
        if (host.findOutgoing(out.jobId())) |old| host.removeOutgoing(old);
        try host.outgoing.append(host.hosts.gpa, out);
    }

    fn confirm(host: *Host, news: wire.Offset) !void {
        try host.mutex.lock(host.hosts.io);
        defer host.mutex.unlock(host.hosts.io);
        const index = host.findOutgoing(news.id) orelse return;
        host.outgoing.items[index].confirm(news.bytes);
    }

    /// Stops sending the job's output, and remembers to tell the host once it is deleted.
    fn noteDrop(host: *Host, id: []const u8) !void {
        const gpa = host.hosts.gpa;
        try host.mutex.lock(host.hosts.io);
        defer host.mutex.unlock(host.hosts.io);
        if (host.findOutgoing(id)) |index| host.removeOutgoing(index);
        try host.dropping.ensureUnusedCapacity(gpa, 1);
        host.dropping.appendAssumeCapacity(try gpa.dupe(u8, id));
    }

    /// One of `dropping` that is gone, the caller frees it.
    fn takeDropped(host: *Host) !?[]u8 {
        try host.mutex.lock(host.hosts.io);
        defer host.mutex.unlock(host.hosts.io);
        for (host.dropping.items, 0..) |id, i| {
            if (!host.hosts.guests.has(host.name(), id)) return host.dropping.swapRemove(i);
        }
        return null;
    }
};

/// `keys_dir` and `guests` must outlive it.
pub fn init(gpa: Allocator, io: Io, keys_dir: Io.Dir, guests: *Guests) Hosts {
    return .{ .gpa = gpa, .io = io, .keys_dir = keys_dir, .guests = guests };
}

/// Frees what was published. Every `serve` must have returned.
pub fn deinit(hosts: *Hosts) void {
    hosts.list.deinit(hosts.gpa);
    freeWorkers(hosts.gpa, hosts.workers);
    hosts.* = undefined;
}

/// Runs the session of the host `peer` until it ends. An older one of the same host, which lost its connection
/// without noticing yet, is ended first.
pub fn serve(hosts: *Hosts, session: *Session, peer: *const keys.Found) void {
    var host: Host = .{ .hosts = hosts, .peer = peer, .session = session };
    defer host.deinit();
    while (!(hosts.add(&host) catch |e| {
        log.warn("cannot serve host {s}: {t}", .{ peer.name(), e });
        return;
    })) hosts.io.sleep(.fromMilliseconds(replace_check_ms), .awake) catch return;
    defer hosts.remove(&host);
    // Renamed or unpaired while it connected: the host dials again and finds out.
    if (!hosts.hasKey(peer)) return;
    hosts.guests.setHere(peer.name(), true);
    defer hosts.leave(&host);
    log.info("host {s} connected", .{peer.name()});
    const reason = session.run(&host);
    log.info("host {s} disconnected: {t}", .{ peer.name(), reason });
}

/// Sends every host, connected now or later, what `workers` can do for it, if that changed. Whether there is room
/// for a job they get from `guests`.
pub fn publish(hosts: *Hosts, workers: []const Worker, is_farm: bool) Allocator.Error!void {
    hosts.mutex.lockUncancelable(hosts.io);
    defer hosts.mutex.unlock(hosts.io);
    if (hosts.generation > 0 and hosts.is_farm == is_farm and sameWorkers(hosts.workers, workers)) return;
    const copy = try copyWorkers(hosts.gpa, workers);
    freeWorkers(hosts.gpa, hosts.workers);
    hosts.workers = copy;
    hosts.is_farm = is_farm;
    hosts.generation += 1;
}

fn sameWorkers(a: []const Worker, b: []const Worker) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!std.mem.eql(u8, x.name, y.name) or !x.caps.eql(y.caps)) return false;
    return true;
}

fn copyWorkers(gpa: Allocator, workers: []const Worker) Allocator.Error![]Worker {
    const copy = try gpa.alloc(Worker, workers.len);
    var count: usize = 0;
    errdefer {
        for (copy[0..count]) |*worker| freeWorker(gpa, worker);
        gpa.free(copy);
    }
    for (workers, copy) |from, *to| {
        const name = try gpa.dupe(u8, from.name);
        errdefer gpa.free(name);
        to.* = .{ .name = name, .caps = try from.caps.clone(gpa) };
        count += 1;
    }
    return copy;
}

fn freeWorkers(gpa: Allocator, workers: []Worker) void {
    for (workers) |*worker| freeWorker(gpa, worker);
    gpa.free(workers);
}

fn freeWorker(gpa: Allocator, worker: *Worker) void {
    gpa.free(worker.name);
    worker.caps.deinit(gpa);
}

/// Tells the host `name` to forget the key, if it is connected, and drops its jobs.
pub fn unpair(hosts: *Hosts, name: []const u8) void {
    hosts.guests.dropAll(name);
    hosts.mutex.lockUncancelable(hosts.io);
    defer hosts.mutex.unlock(hosts.io);
    for (hosts.list.items) |host| {
        if (std.mem.eql(u8, host.name(), name)) host.leaving.store(true, .release);
    }
}

/// The host `name` is called `to` now. Its connection ends, it comes back under the new name. Call it once the
/// key is renamed.
pub fn rename(hosts: *Hosts, name: []const u8, to: []const u8) void {
    hosts.mutex.lockUncancelable(hosts.io);
    defer hosts.mutex.unlock(hosts.io);
    var is_connected = false;
    for (hosts.list.items) |host| {
        if (!std.mem.eql(u8, host.name(), name)) continue;
        @memcpy(host.renamed_buffer[0..to.len], to);
        host.renamed_length = to.len;
        host.session.close();
        is_connected = true;
    }
    // Otherwise `leave` does it, a message that arrives until then still means the old name.
    if (!is_connected) hosts.guests.rename(name, to);
}

/// The session of `host` ended, its jobs wait for the next one.
fn leave(hosts: *Hosts, host: *Host) void {
    hosts.mutex.lockUncancelable(hosts.io);
    defer hosts.mutex.unlock(hosts.io);
    if (host.renamed()) |to| hosts.guests.rename(host.name(), to);
    hosts.guests.setHere(host.renamed() orelse host.name(), false);
}

fn hasKey(hosts: *Hosts, peer: *const keys.Found) bool {
    var psk = (keys.load(hosts.io, hosts.keys_dir, peer.name()) catch return false) orelse return false;
    defer std.crypto.secureZero(u8, &psk);
    return std.mem.eql(u8, &psk, &peer.psk);
}

/// True once after a host unpaired and its key was deleted here.
pub fn takeKeysChanged(hosts: *Hosts) bool {
    return hosts.keys_changed.swap(false, .acquire);
}

/// False while another connection of the same host is still there, which it closes.
fn add(hosts: *Hosts, host: *Host) Allocator.Error!bool {
    hosts.mutex.lockUncancelable(hosts.io);
    defer hosts.mutex.unlock(hosts.io);
    for (hosts.list.items) |other| {
        if (!std.mem.eql(u8, other.renamed() orelse other.name(), host.name())) continue;
        other.session.close();
        return false;
    }
    try hosts.list.append(hosts.gpa, host);
    return true;
}

fn remove(hosts: *Hosts, host: *Host) void {
    hosts.mutex.lockUncancelable(hosts.io);
    defer hosts.mutex.unlock(hosts.io);
    const index = std.mem.findScalar(*Host, hosts.list.items, host) orelse unreachable;
    _ = hosts.list.swapRemove(index);
}

/// The status if `host` doesn't know it yet. The caller frees it.
fn nextStatus(hosts: *Hosts, host: *Host) !?[]u8 {
    const room = hosts.guests.room(host.name());
    hosts.mutex.lockUncancelable(hosts.io);
    defer hosts.mutex.unlock(hosts.io);
    if (hosts.generation == 0) return null;
    if (hosts.generation == host.sent_generation and std.meta.eql(host.sent_room, room)) return null;
    var arena: std.heap.ArenaAllocator = .init(hosts.gpa);
    defer arena.deinit();
    // A farm never sends a job back to its host, so what only that one can do doesn't count.
    var parts: std.ArrayList(Capabilities) = .empty;
    for (hosts.workers) |worker| {
        if (!std.mem.eql(u8, worker.name, host.name())) try parts.append(arena.allocator(), worker.caps);
    }
    const text = try device_status.render(hosts.gpa, room, hosts.is_farm, try Capabilities.unite(arena.allocator(), parts.items));
    host.sent_generation = hosts.generation;
    host.sent_room = room;
    return text;
}
