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
/// Guarded by `mutex`, like `status` and `generation`.
list: std.ArrayList(*Host) = .empty,
status: []u8 = &.{},
/// Counts the published statuses, 0 is none yet.
generation: u32 = 0,
/// Set when a host unpaired and its key was deleted here.
keys_changed: std.atomic.Value(bool) = .init(false),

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
    /// Only `tick` uses these three.
    sent_generation: u32 = 0,
    seen_changes: u64 = 0,
    listed: bool = false,
    mutex: Io.Mutex = .init,
    /// Guarded by `mutex`, like `dropping`.
    outgoing: ?Outgoing = null,
    /// Jobs whose end the host waits to hear about.
    dropping: std.ArrayList([]u8) = .empty,

    fn deinit(host: *Host) void {
        if (host.outgoing) |*out| out.deinit();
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
        if (try hosts.copyNewer(&host.sent_generation)) |text| {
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
        return if (host.outgoing) |*out| out else null;
    }

    /// The output can't be read, so the job failed after all.
    pub fn readFailed(host: *Host) void {
        const out = &host.outgoing.?;
        host.hosts.guests.failOutput(host.name(), out.jobId());
        out.deinit();
        host.outgoing = null;
    }

    fn sendFile(host: *Host, out: Outgoing) !void {
        try host.mutex.lock(host.hosts.io);
        defer host.mutex.unlock(host.hosts.io);
        if (host.outgoing) |*old| old.deinit();
        host.outgoing = out;
    }

    fn confirm(host: *Host, news: wire.Offset) !void {
        try host.mutex.lock(host.hosts.io);
        defer host.mutex.unlock(host.hosts.io);
        const out = host.outgoingFile() orelse return;
        if (std.mem.eql(u8, out.jobId(), news.id)) out.confirm(news.bytes);
    }

    /// Stops sending the job's output, and remembers to tell the host once it is deleted.
    fn noteDrop(host: *Host, id: []const u8) !void {
        const gpa = host.hosts.gpa;
        try host.mutex.lock(host.hosts.io);
        defer host.mutex.unlock(host.hosts.io);
        if (host.outgoing) |*out| if (std.mem.eql(u8, out.jobId(), id)) {
            out.deinit();
            host.outgoing = null;
        };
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

/// Frees the status. Every `serve` must have returned.
pub fn deinit(hosts: *Hosts) void {
    hosts.list.deinit(hosts.gpa);
    hosts.gpa.free(hosts.status);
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

/// Sends every host, connected now or later, what this device can do and whether it is busy, if that changed.
pub fn publish(hosts: *Hosts, busy: bool, caps: Capabilities) Allocator.Error!void {
    const text = try device_status.render(hosts.gpa, busy, caps);
    hosts.mutex.lockUncancelable(hosts.io);
    defer hosts.mutex.unlock(hosts.io);
    if (std.mem.eql(u8, text, hosts.status)) return hosts.gpa.free(text);
    hosts.gpa.free(hosts.status);
    hosts.status = text;
    hosts.generation += 1;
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

/// True while a host is being told to forget the key, the port must stay open for that.
pub fn anyLeaving(hosts: *Hosts) bool {
    hosts.mutex.lockUncancelable(hosts.io);
    defer hosts.mutex.unlock(hosts.io);
    for (hosts.list.items) |host| {
        if (host.leaving.load(.acquire)) return true;
    }
    return false;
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

/// A copy of the status if it is newer than `seen.*`, which it updates. The caller frees it.
fn copyNewer(hosts: *Hosts, seen: *u32) !?[]u8 {
    hosts.mutex.lockUncancelable(hosts.io);
    defer hosts.mutex.unlock(hosts.io);
    if (hosts.generation == seen.*) return null;
    const text = try hosts.gpa.dupe(u8, hosts.status);
    seen.* = hosts.generation;
    return text;
}
