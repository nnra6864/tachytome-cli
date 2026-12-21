//! Accepts other daemons on the daemon's port, on all IPv4 interfaces. The accept loop and each connection
//! run as `Io` tasks, so the main loop never waits on the network, and `stop` cancels them, which interrupts
//! a blocked accept or read. A pairing connection gets `constants.pair_timeout_s` for all of it.
//! Must not move between `start` and `stop`.

const std = @import("std");
const builtin = @import("builtin");
const Channel = @import("Channel.zig");
const constants = @import("constants.zig");
const deadline = @import("deadline.zig");
const keys = @import("keys.zig");
const log = @import("log.zig");
const pairing = @import("pairing.zig");
const Window = @import("Window.zig");

const Listener = @This();
const Io = std.Io;
const secureZero = std.crypto.secureZero;

/// Pairing messages are a few hundred bytes at most.
const stream_buffer_size = 1024;

server: Io.net.Server,
accept_task: Io.Future(void),
connections: Io.Group,
window: *Window,
keys_dir: Io.Dir,
own_name: []const u8,

/// Without it a restart within a minute of a pairing cannot bind, the old connections sit in TIME_WAIT.
/// On Windows SO_REUSEADDR would let another process share the port, so it stays off there.
const reuse_address = builtin.os.tag != .windows;

/// Opens `port_number` (0 picks a free one) and starts accepting. Connections that pair claim `window`, store the
/// key in `keys_dir` and pair under `own_name`, which must outlive the listener.
pub fn start(listener: *Listener, io: Io, port_number: u16, window: *Window, keys_dir: Io.Dir, own_name: []const u8) !void {
    const address: Io.net.IpAddress = .{ .ip4 = .unspecified(port_number) };
    listener.* = .{
        .server = try address.listen(io, .{ .reuse_address = reuse_address }),
        .accept_task = undefined,
        .connections = .init,
        .window = window,
        .keys_dir = keys_dir,
        .own_name = own_name,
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

fn serve(listener: *Listener, io: Io, stream: Io.net.Stream) void {
    defer stream.close(io);
    deadline.run(io, .fromSeconds(constants.pair_timeout_s), exchange, .{ listener, io, stream }) catch |e| switch (e) {
        error.Canceled => {},
        else => log.info("a pairing connection ended: {t}", .{e}),
    };
}

/// Hello and kind, then the device's side of the pairing. Sessions are not built yet, so they are closed.
fn exchange(listener: *Listener, io: Io, stream: Io.net.Stream) !void {
    var buffers: [2][stream_buffer_size]u8 = undefined;
    defer secureZero(u8, std.mem.asBytes(&buffers));
    var stream_reader = stream.reader(io, &buffers[0]);
    var stream_writer = stream.writer(io, &buffers[1]);
    const reader = &stream_reader.interface;
    const writer = &stream_writer.interface;
    try Channel.acceptHello(reader, writer);
    if (try reader.takeByte() != constants.pair_kind) return;

    var code: [Window.code_length]u8 = undefined;
    defer secureZero(u8, &code);
    const taken = listener.window.claim(io, &code);
    var used = false;
    var accepted = pairing.accept(io, reader, writer, taken.window, listener.own_name, &used) catch |e| {
        listener.window.release(io, taken, used, if (used) failure(e) else null);
        return e;
    };
    defer accepted.deinit();
    const peer = accepted.paired.name();
    keys.save(io, listener.keys_dir, peer, accepted.paired.psk) catch |e| {
        listener.window.release(io, taken, used, failure(e));
        return e;
    };
    accepted.confirm() catch |e| {
        // The host stores the key only after this ack, so it has none: drop ours to match.
        _ = keys.remove(io, listener.keys_dir, peer) catch |re| log.warn("cannot drop the key of {s}: {t}", .{ peer, re });
        listener.window.release(io, taken, used, failure(e));
        return e;
    };
    listener.window.release(io, taken, used, .ok(peer));
}

fn failure(err: anyerror) Window.Outcome {
    return .{ .error_kind = if (err == error.WrongCode) .wrong_code else .failed };
}
