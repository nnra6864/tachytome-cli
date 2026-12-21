//! Accepts other daemons on the daemon's port, on all IPv4 interfaces. The accept loop and each connection
//! run as `Io` tasks, so the main loop never waits on the network, and `stop` cancels them, which interrupts
//! a blocked accept or read. A connection gets `constants.pair_timeout_s` to pair or to open its session.
//! Must not move between `start` and `stop`.

const std = @import("std");
const builtin = @import("builtin");
const Channel = @import("Channel.zig");
const constants = @import("constants.zig");
const deadline = @import("deadline.zig");
const Hosts = @import("Hosts.zig");
const keys = @import("keys.zig");
const log = @import("log.zig");
const pairing = @import("pairing.zig");
const peer_id = @import("peer_id.zig");
const Session = @import("Session.zig");
const tcp = @import("tcp.zig");
const Window = @import("Window.zig");

const Listener = @This();
const Io = std.Io;
const secureZero = std.crypto.secureZero;

const stream_buffer_size = 4096;

server: Io.net.Server,
accept_task: Io.Future(void),
connections: Io.Group,
window: *Window,
hosts: *Hosts,
keys_dir: Io.Dir,
own_name: []const u8,
own_id: peer_id.Id,

/// Without it a restart within a minute of a pairing cannot bind, the old connections sit in TIME_WAIT.
/// On Windows SO_REUSEADDR would let another process share the port, so it stays off there.
const reuse_address = builtin.os.tag != .windows;

/// Opens `port_number` (0 picks a free one) and starts accepting. Connections that pair claim `window`, store the
/// key in `keys_dir` and pair under `own_name`, which must outlive the listener, and `own_id`. Sessions go to `hosts`.
pub fn start(listener: *Listener, io: Io, port_number: u16, window: *Window, hosts: *Hosts, keys_dir: Io.Dir, own_name: []const u8, own_id: peer_id.Id) !void {
    const address: Io.net.IpAddress = .{ .ip4 = .unspecified(port_number) };
    listener.* = .{
        .server = try address.listen(io, .{ .reuse_address = reuse_address }),
        .accept_task = undefined,
        .connections = .init,
        .window = window,
        .hosts = hosts,
        .keys_dir = keys_dir,
        .own_name = own_name,
        .own_id = own_id,
    };
    errdefer listener.server.deinit(io);
    listener.accept_task = try io.concurrent(acceptLoop, .{ listener, io });
}

/// The port it listens on.
pub fn port(listener: *const Listener) u16 {
    return listener.server.socket.address.getPort();
}

/// Stops accepting, ends every open connection and closes the port.
pub fn stop(listener: *Listener, io: Io) void {
    listener.accept_task.cancel(io);
    listener.connections.cancel(io);
    listener.server.deinit(io);
    listener.* = undefined;
}

fn acceptLoop(listener: *Listener, io: Io) void {
    while (true) {
        const stream = listener.server.accept(io) catch |e| switch (e) {
            error.Canceled => return,
            error.ConnectionAborted, error.BlockedByFirewall, error.ProtocolFailure => continue,
            else => {
                log.warn("cannot accept a connection: {t}", .{e});
                io.sleep(.fromMilliseconds(constants.accept_retry_ms), .awake) catch return;
                continue;
            },
        };
        listener.connections.concurrent(io, serve, .{ listener, io, stream }) catch |e| {
            log.warn("cannot take a connection: {t}", .{e});
            stream.close(io);
        };
    }
}

/// A session that opened, and the host it is with.
const Opened = struct {
    session: Session,
    peer: keys.Found,
};

fn serve(listener: *Listener, io: Io, stream: Io.net.Stream) void {
    defer stream.close(io);
    tcp.setNoDelay(stream);
    var buffers: [2][stream_buffer_size]u8 = undefined;
    defer secureZero(u8, std.mem.asBytes(&buffers));
    var reader = stream.reader(io, &buffers[0]);
    var writer = stream.writer(io, &buffers[1]);
    var opened: ?Opened = null;
    defer if (opened) |*o| {
        o.session.deinit();
        o.peer.deinit();
    };
    deadline.run(io, .fromSeconds(constants.pair_timeout_s), begin, .{ listener, io, &reader.interface, &writer.interface, &opened }) catch |e| {
        if (e != error.Canceled) log.info("a connection ended: {t}", .{e});
        return;
    };
    if (opened) |*o| listener.hosts.serve(&o.session, &o.peer);
}

/// Hello and kind, then a whole pairing, or opening a session into `opened`.
fn begin(listener: *Listener, io: Io, reader: *Io.Reader, writer: *Io.Writer, opened: *?Opened) anyerror!void {
    try Channel.acceptHello(reader, writer);
    switch (try reader.takeByte()) {
        constants.pair_kind => try listener.pair(io, reader, writer),
        constants.session_kind => {
            var peer: keys.Found = undefined;
            const session = try Session.accept(listener.hosts.gpa, io, reader, writer, listener.own_name, listener.keys_dir, &peer);
            opened.* = .{ .session = session, .peer = peer };
        },
        else => return error.BadKind,
    }
}

/// The device's side of a pairing.
fn pair(listener: *Listener, io: Io, reader: *Io.Reader, writer: *Io.Writer) !void {
    var code: [Window.code_length]u8 = undefined;
    defer secureZero(u8, &code);
    const taken = listener.window.claim(io, &code);
    var used = false;
    var accepted = pairing.accept(io, reader, writer, taken.window, listener.own_name, &used) catch |e| {
        listener.window.release(io, taken, used, if (used) failure(e) else null);
        return e;
    };
    defer accepted.deinit();
    listener.store(io, &accepted) catch |e| {
        listener.window.release(io, taken, used, failure(e));
        return e;
    };
    listener.window.release(io, taken, used, .ok(accepted.paired.name()));
}

/// Stores the key of the host that paired, then acks it.
fn store(listener: *Listener, io: Io, accepted: *pairing.Accepted) !void {
    const host = &accepted.paired;
    const id_name = peer_id.toHex(host.id);
    var known = try keys.findPeer(io, listener.keys_dir, host.id);
    defer if (known) |*found| found.deinit();
    const name = if (known) |*found| found.name() else if (try listener.isTaken(io, host.name())) &id_name else host.name();
    var before = keys.read(io, listener.keys_dir, name) catch |e| switch (e) {
        error.BadKey => null,
        else => return e,
    };
    defer if (before) |*found| found.deinit();
    try keys.savePaired(io, listener.keys_dir, name, host);
    accepted.confirm(listener.own_id) catch |e| {
        // The host stores the key only after this ack, so it still has the earlier one, if any: go back to match.
        listener.undo(io, name, if (before) |*found| found else null) catch |ue| log.warn("cannot drop the key of {s}: {t}", .{ name, ue });
        return e;
    };
    if (!std.mem.eql(u8, name, host.name())) log.info("host {s} is called {s} here", .{ host.name(), name });
}

fn undo(listener: *Listener, io: Io, name: []const u8, before: ?*const keys.Found) !void {
    if (before) |found| return keys.restore(io, listener.keys_dir, name, found);
    _ = try keys.remove(io, listener.keys_dir, name);
}

/// Whether another install has `name`. A key without an id may be an old one of the same host, so that doesn't count.
fn isTaken(listener: *Listener, io: Io, name: []const u8) !bool {
    var found = (keys.read(io, listener.keys_dir, name) catch |e| switch (e) {
        error.BadKey => return false,
        else => return e,
    }) orelse return false;
    defer found.deinit();
    return found.peer != null;
}

fn failure(err: anyerror) Window.Outcome {
    return .{ .error_kind = if (err == error.WrongCode) .wrong_code else .failed };
}
