//! The host's connection to one device: dials it, keeps the session up and redials with backoff, on its own
//! task. The main loop takes what changed with `take`. Lives on the heap, the task holds a pointer to it.

const std = @import("std");
const Capabilities = @import("Capabilities.zig");
const constants = @import("constants.zig");
const deadline = @import("deadline.zig");
const device_status = @import("device_status.zig");
const Devices = @import("Devices.zig");
const keys = @import("keys.zig");
const log = @import("log.zig");
const Session = @import("Session.zig");
const tcp = @import("tcp.zig");

const Link = @This();
const Allocator = std.mem.Allocator;
const Io = std.Io;
const secureZero = std.crypto.secureZero;

const stream_buffer_size = 4096;

/// What every link of this daemon shares, must outlive them.
pub const Shared = struct {
    gpa: Allocator,
    io: Io,
    keys_dir: Io.Dir,
    own_name: []const u8,
    /// Set when a device unpaired and its key was deleted here.
    keys_changed: std.atomic.Value(bool) = .init(false),
};

shared: *Shared,
name: []u8,
address: []u8,
psk: [keys.psk_length]u8,
task: Io.Future(void),
done: std.atomic.Value(bool) = .init(false),
leaving: std.atomic.Value(bool),
mutex: Io.Mutex = .init,
/// Guarded by `mutex`, like `changed`.
update: Devices.Update = .{},
changed: bool = false,
/// Only the task uses the rest.
opened: bool = false,
told: bool = false,
last_reason: ?anyerror = null,

/// Starts dialing. A `leaving` link connects once, only to tell the device to forget the key.
pub fn create(shared: *Shared, name: []const u8, address: []const u8, psk: [keys.psk_length]u8, leaving: bool) !*Link {
    const gpa = shared.gpa;
    const link = try gpa.create(Link);
    errdefer gpa.destroy(link);
    const own_copy = try gpa.dupe(u8, name);
    errdefer gpa.free(own_copy);
    const address_copy = try gpa.dupe(u8, address);
    errdefer gpa.free(address_copy);
    link.* = .{
        .shared = shared,
        .name = own_copy,
        .address = address_copy,
        .psk = psk,
        .task = undefined,
        .leaving = .init(leaving),
    };
    errdefer secureZero(u8, &link.psk);
    link.task = try shared.io.concurrent(work, .{link});
    return link;
}

/// Ends the connection at once and frees the link.
pub fn destroy(link: *Link) void {
    const gpa = link.shared.gpa;
    link.task.cancel(link.shared.io);
    if (link.update.caps) |*caps| caps.deinit(gpa);
    secureZero(u8, &link.psk);
    gpa.free(link.name);
    gpa.free(link.address);
    gpa.destroy(link);
}

/// Tells the device to forget the key if it can be reached, then the link is `isDone`.
pub fn leave(link: *Link) void {
    link.leaving.store(true, .release);
}

/// True once `leave` was called.
pub fn isLeaving(link: *const Link) bool {
    return link.leaving.load(.acquire);
}

/// True when the task ended by itself: it left, or the device unpaired.
pub fn isDone(link: *const Link) bool {
    return link.done.load(.acquire);
}

/// What changed since the last call, null if nothing did. The caller owns its `caps`.
pub fn take(link: *Link) ?Devices.Update {
    const io = link.shared.io;
    link.mutex.lockUncancelable(io);
    defer link.mutex.unlock(io);
    if (!link.changed) return null;
    link.changed = false;
    defer link.update.caps = null;
    return link.update;
}

fn work(link: *Link) void {
    defer link.done.store(true, .release);
    var failures: usize = 0;
    while (true) {
        const last = link.isLeaving();
        link.opened = false;
        const reason = link.connect();
        if (reason == error.Canceled) return;
        link.lost(reason);
        if (last or link.told or reason == error.Unpaired) return;
        if (link.opened) failures = 0;
        const wait_ms = constants.redial_backoff_ms[@min(failures, constants.redial_backoff_ms.len - 1)];
        failures += 1;
        link.shared.io.sleep(.fromMilliseconds(wait_ms), .awake) catch return;
    }
}

/// Connects and stays connected, returns why that ended.
fn connect(link: *Link) anyerror {
    const io = link.shared.io;
    var stream: ?Io.net.Stream = null;
    defer if (stream) |s| s.close(io);
    deadline.run(io, .fromSeconds(constants.dial_timeout_s), tcp.connect, .{ io, link.address, &stream }) catch |e| return e;
    var buffers: [2][stream_buffer_size]u8 = undefined;
    var reader = stream.?.reader(io, &buffers[0]);
    var writer = stream.?.writer(io, &buffers[1]);
    var session: ?Session = null;
    defer if (session) |*s| s.deinit();
    deadline.run(io, .fromSeconds(constants.dial_timeout_s), open, .{ link, &reader.interface, &writer.interface, &session }) catch |e| return e;
    link.opened = true;
    link.last_reason = null;
    log.info("connected to device {s}", .{link.name});
    return session.?.run(link);
}

fn open(link: *Link, reader: *Io.Reader, writer: *Io.Writer, session: *?Session) anyerror!void {
    const shared = link.shared;
    session.* = try Session.dial(shared.gpa, shared.io, reader, writer, shared.own_name, link.psk);
}

/// For `Session.run`.
pub fn handle(link: *Link, message: Session.Message) !void {
    const shared = link.shared;
    const io = shared.io;
    switch (message) {
        .status => |text| {
            const status = try device_status.parse(shared.gpa, text);
            link.mutex.lockUncancelable(io);
            defer link.mutex.unlock(io);
            if (link.update.caps) |*unread| unread.deinit(shared.gpa);
            link.update.caps = status.caps;
            link.update.state = if (status.busy) .busy else .idle;
            link.update.last_seen = Io.Clock.real.now(io).toSeconds();
            link.changed = true;
        },
        .rtt_ms => |rtt_ms| {
            link.mutex.lockUncancelable(io);
            defer link.mutex.unlock(io);
            link.update.last_seen = Io.Clock.real.now(io).toSeconds();
            if (link.update.rtt_ms != rtt_ms) link.changed = true;
            link.update.rtt_ms = rtt_ms;
        },
        .unpair => {
            if (try keys.removeIfSame(io, shared.keys_dir, link.name, link.psk)) log.info("device {s} unpaired", .{link.name});
            shared.keys_changed.store(true, .release);
            return error.Unpaired;
        },
    }
}

/// For `Session.run`.
pub fn tick(link: *Link, session: *Session) !void {
    if (!link.isLeaving()) return;
    link.told = true;
    try session.sendUnpair();
}

fn lost(link: *Link, reason: anyerror) void {
    // Redials go on for as long as the device is away, so each reason is logged once.
    const said = if (link.last_reason) |last| last == reason else false;
    if (link.opened) {
        log.info("disconnected from device {s}: {t}", .{ link.name, reason });
    } else if (!said) {
        log.info("cannot reach device {s}: {t}", .{ link.name, reason });
        link.last_reason = reason;
    }
    const io = link.shared.io;
    link.mutex.lockUncancelable(io);
    defer link.mutex.unlock(io);
    const state: Devices.RemoteState = if (reason == error.UnknownKey) .unpaired else .offline;
    if (link.update.state == state and link.update.rtt_ms == null) return;
    link.update.state = state;
    link.update.rtt_ms = null;
    link.changed = true;
}
