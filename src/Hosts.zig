//! The device's side of sessions: the hosts connected right now, and the status they all get.
//! The listener's connection tasks `serve` them, the main loop publishes the status and unpairs.
//! Must not move while the listener runs.

const std = @import("std");
const Capabilities = @import("Capabilities.zig");
const device_status = @import("device_status.zig");
const keys = @import("keys.zig");
const log = @import("log.zig");
const Session = @import("Session.zig");

const Hosts = @This();
const Allocator = std.mem.Allocator;
const Io = std.Io;

gpa: Allocator,
io: Io,
keys_dir: Io.Dir,
mutex: Io.Mutex = .init,
/// Guarded by `mutex`, like `status` and `generation`.
list: std.ArrayList(*Host) = .empty,
status: []u8 = &.{},
/// Counts the published statuses, 0 is none yet.
generation: u32 = 0,
/// Set when a host unpaired and its key was deleted here.
keys_changed: std.atomic.Value(bool) = .init(false),

/// One connected host, lives in `serve`'s frame.
const Host = struct {
    hosts: *Hosts,
    peer: *const keys.Found,
    leaving: std.atomic.Value(bool) = .init(false),
    sent_generation: u32 = 0,

    pub fn handle(host: *Host, message: Session.Message) !void {
        if (message != .unpair) return;
        const hosts = host.hosts;
        const name = host.peer.name();
        if (try keys.removeIfSame(hosts.io, hosts.keys_dir, name, host.peer.psk)) log.info("host {s} unpaired", .{name});
        hosts.keys_changed.store(true, .release);
        return error.Unpaired;
    }

    pub fn tick(host: *Host, session: *Session) !void {
        if (host.leaving.load(.acquire)) return session.sendUnpair();
        const text = try host.hosts.copyNewer(&host.sent_generation) orelse return;
        defer host.hosts.gpa.free(text);
        try session.sendStatus(text);
    }
};

/// `keys_dir` must outlive it.
pub fn init(gpa: Allocator, io: Io, keys_dir: Io.Dir) Hosts {
    return .{ .gpa = gpa, .io = io, .keys_dir = keys_dir };
}

/// Frees the status. Every `serve` must have returned.
pub fn deinit(hosts: *Hosts) void {
    hosts.list.deinit(hosts.gpa);
    hosts.gpa.free(hosts.status);
    hosts.* = undefined;
}

/// Runs the session of the host `peer` until it ends.
pub fn serve(hosts: *Hosts, session: *Session, peer: *const keys.Found) void {
    var host: Host = .{ .hosts = hosts, .peer = peer };
    hosts.add(&host) catch |e| {
        log.warn("cannot serve host {s}: {t}", .{ peer.name(), e });
        return;
    };
    defer hosts.remove(&host);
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

/// Tells the host `name` to forget the key, if it is connected.
pub fn unpair(hosts: *Hosts, name: []const u8) void {
    hosts.mutex.lockUncancelable(hosts.io);
    defer hosts.mutex.unlock(hosts.io);
    for (hosts.list.items) |host| {
        if (std.mem.eql(u8, host.peer.name(), name)) host.leaving.store(true, .release);
    }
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

fn add(hosts: *Hosts, host: *Host) Allocator.Error!void {
    hosts.mutex.lockUncancelable(hosts.io);
    defer hosts.mutex.unlock(hosts.io);
    try hosts.list.append(hosts.gpa, host);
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
