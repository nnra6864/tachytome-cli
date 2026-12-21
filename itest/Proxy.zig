//! A TCP proxy on loopback that stands in for a bad network: it can cut the open connections, refuse new
//! ones, and slow both directions down.

const std = @import("std");

const Proxy = @This();
const Io = std.Io;

const buffer_size = 64 * 1024;

gpa: std.mem.Allocator,
io: Io,
target_port: u16,
server: Io.net.Server,
accept_task: Io.Future(void),
connections: Io.Group = .init,
/// Every cut ends the connections of the generations before it.
generation: std.atomic.Value(u32) = .init(0),
blocked: std.atomic.Value(bool) = .init(false),
/// Bytes per second and direction, 0 for no limit.
rate: std.atomic.Value(u64) = .init(0),
/// Bytes that went to the target.
sent: std.atomic.Value(u64) = .init(0),

/// Listens on a free port and forwards to `target_port`.
pub fn start(gpa: std.mem.Allocator, io: Io, target_port: u16) !*Proxy {
    const proxy = try gpa.create(Proxy);
    errdefer gpa.destroy(proxy);
    const any_port: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    proxy.* = .{ .gpa = gpa, .io = io, .target_port = target_port, .server = try any_port.listen(io, .{}), .accept_task = undefined };
    errdefer proxy.server.deinit(io);
    proxy.accept_task = try io.concurrent(accept, .{proxy});
    return proxy;
}

/// Closes everything and frees it.
pub fn stop(proxy: *Proxy) void {
    proxy.accept_task.cancel(proxy.io);
    proxy.connections.cancel(proxy.io);
    proxy.server.deinit(proxy.io);
    proxy.gpa.destroy(proxy);
}

pub fn port(proxy: *const Proxy) u16 {
    return proxy.server.socket.address.getPort();
}

/// Ends every open connection, new ones are fine.
pub fn cut(proxy: *Proxy) void {
    _ = proxy.generation.fetchAdd(1, .monotonic);
}

/// Ends every open connection, and new ones right away until it is called with false.
pub fn block(proxy: *Proxy, blocked: bool) void {
    proxy.blocked.store(blocked, .monotonic);
    if (blocked) proxy.cut();
}

pub fn setRate(proxy: *Proxy, bytes_per_second: u64) void {
    proxy.rate.store(bytes_per_second, .monotonic);
}

fn accept(proxy: *Proxy) void {
    while (true) {
        const stream = proxy.server.accept(proxy.io) catch return;
        if (proxy.blocked.load(.monotonic)) {
            stream.close(proxy.io);
            continue;
        }
        proxy.connections.concurrent(proxy.io, serve, .{ proxy, stream }) catch stream.close(proxy.io);
    }
}

fn serve(proxy: *Proxy, near: Io.net.Stream) void {
    const io = proxy.io;
    defer near.close(io);
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(proxy.target_port) };
    const far = address.connect(io, .{ .mode = .stream }) catch return;
    defer far.close(io);
    const Outcome = union(enum) { there: void, back: void, cut: void };
    var buffer: [3]Outcome = undefined;
    var select: Io.Select(Outcome) = .init(io, &buffer);
    defer select.cancelDiscard();
    select.concurrent(.there, forward, .{ proxy, near, far, &proxy.sent }) catch return;
    var ignored: std.atomic.Value(u64) = .init(0);
    select.concurrent(.back, forward, .{ proxy, far, near, &ignored }) catch return;
    select.concurrent(.cut, waitCut, .{ proxy, proxy.generation.load(.monotonic) }) catch return;
    _ = select.await() catch return;
}

fn waitCut(proxy: *Proxy, generation: u32) void {
    while (proxy.generation.load(.monotonic) == generation) proxy.io.sleep(.fromMilliseconds(10), .awake) catch return;
}

fn forward(proxy: *Proxy, from: Io.net.Stream, to: Io.net.Stream, count: *std.atomic.Value(u64)) void {
    const io = proxy.io;
    var in_buffer: [buffer_size]u8 = undefined;
    var out_buffer: [16]u8 = undefined;
    var reader = from.reader(io, &in_buffer);
    var writer = to.writer(io, &out_buffer);
    while (true) {
        reader.interface.fillMore() catch return;
        const bytes = reader.interface.buffered();
        writer.interface.writeAll(bytes) catch return;
        writer.interface.flush() catch return;
        _ = count.fetchAdd(bytes.len, .monotonic);
        const rate = proxy.rate.load(.monotonic);
        if (rate > 0) io.sleep(.fromMilliseconds(@intCast(bytes.len * 1000 / rate)), .awake) catch return;
        reader.interface.tossBuffered();
    }
}
