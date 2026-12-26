//! Accepts other daemons on the daemon's port, on all interfaces, IPv4 and IPv6. The accept loops and each connection
//! run as `Io` tasks, so the main loop never waits on the network, and `stop` cancels them, which interrupts
//! a blocked accept or read. A connection gets `constants.pair_timeout_s` to pair or to open its session,
//! and only `constants.pending_max` of them wait for that at once.
//! Must not move between `start` and `stop`.

const std = @import("std");
const Ask = @import("Ask.zig");
const asking = @import("asking.zig");
const builtin = @import("builtin");
const Channel = @import("Channel.zig");
const constants = @import("constants.zig");
const deadline = @import("deadline.zig");
const Guests = @import("Guests.zig");
const Hosts = @import("Hosts.zig");
const keys = @import("keys.zig");
const log = @import("log.zig");
const pairing = @import("pairing.zig");
const peer_id = @import("peer_id.zig");
const Pending = @import("Pending.zig");
const Session = @import("Session.zig");
const tcp = @import("tcp.zig");
const Window = @import("Window.zig");

const Listener = @This();
const Io = std.Io;
const secureZero = std.crypto.secureZero;

const stream_buffer_size = 4096;

server: Io.net.Server,
/// The same port on IPv6, null on a machine without it. Its own socket, on Windows one can't take both.
server6: ?Io.net.Server,
accept_task: Io.Future(void),
/// Set when `server6` is.
accept_task6: Io.Future(void),
connections: Io.Group,
pending: Pending,
window: *Window,
ask: *Ask,
hosts: *Hosts,
keys_dir: Io.Dir,
own_name: []const u8,
own_id: peer_id.Id,

/// Without it a restart within a minute of a pairing cannot bind, the old connections sit in TIME_WAIT.
/// On Windows SO_REUSEADDR would let another process share the port, so it stays off there.
const reuse_address = builtin.os.tag != .windows;

/// Opens `port_number` (0 picks a free one) and starts accepting. Connections that pair claim `window` or `ask`, store the
/// key in `keys_dir` and pair under `own_name`, which must outlive the listener, and `own_id`. Sessions go to `hosts`.
pub fn start(listener: *Listener, io: Io, port_number: u16, window: *Window, ask: *Ask, hosts: *Hosts, keys_dir: Io.Dir, own_name: []const u8, own_id: peer_id.Id) !void {
    const address: Io.net.IpAddress = .{ .ip4 = .unspecified(port_number) };
    listener.* = .{
        .server = try address.listen(io, .{ .reuse_address = reuse_address }),
        .server6 = null,
        .accept_task = undefined,
        .accept_task6 = undefined,
        .connections = .init,
        .pending = .{},
        .window = window,
        .ask = ask,
        .hosts = hosts,
        .keys_dir = keys_dir,
        .own_name = own_name,
        .own_id = own_id,
    };
    errdefer listener.server.deinit(io);
    const address6: Io.net.IpAddress = .{ .ip6 = .unspecified(listener.port()) };
    listener.server6 = address6.listen(io, .{ .reuse_address = reuse_address }) catch |e| none: {
        log.info("not listening on IPv6: {t}", .{e});
        break :none null;
    };
    errdefer if (listener.server6) |*server| server.deinit(io);
    listener.accept_task = try io.concurrent(acceptLoop, .{ listener, io, &listener.server });
    errdefer listener.accept_task.cancel(io);
    if (listener.server6) |*server| listener.accept_task6 = try io.concurrent(acceptLoop, .{ listener, io, server });
}

/// The port it listens on.
pub fn port(listener: *const Listener) u16 {
    return listener.server.socket.address.getPort();
}

/// Stops accepting, ends every open connection and closes the port.
pub fn stop(listener: *Listener, io: Io) void {
    listener.accept_task.cancel(io);
    if (listener.server6 != null) listener.accept_task6.cancel(io);
    listener.connections.cancel(io);
    listener.server.deinit(io);
    if (listener.server6) |*server| server.deinit(io);
    listener.* = undefined;
}

fn acceptLoop(listener: *Listener, io: Io, server: *Io.net.Server) void {
    var is_full = false;
    while (true) {
        const stream = server.accept(io) catch |e| switch (e) {
            error.Canceled => return,
            error.ConnectionAborted, error.BlockedByFirewall, error.ProtocolFailure => continue,
            else => {
                log.warn("cannot accept a connection: {t}", .{e});
                io.sleep(.fromMilliseconds(constants.accept_retry_ms), .awake) catch return;
                continue;
            },
        };
        const slot = listener.pending.claim(io, Io.net.Ip6Address.fromAny(stream.socket.address).bytes) orelse {
            // Once per flood, or it would fill the log.
            if (!is_full) log.warn("too many connections that don't get through, closing new ones", .{});
            is_full = true;
            stream.close(io);
            continue;
        };
        is_full = false;
        listener.connections.concurrent(io, serve, .{ listener, io, stream, slot }) catch |e| {
            log.warn("cannot take a connection: {t}", .{e});
            listener.pending.release(io, slot);
            stream.close(io);
        };
    }
}

/// A session that opened, and the host it is with.
const Opened = struct {
    session: Session,
    peer: keys.Found,
};

/// What a connection goes on with once `begin` is through.
const Next = union(enum) {
    done,
    session: Opened,
    /// This connection has `ask`, null until both sides have a number.
    request: ?asking.Agreed,
};

/// `slot` is its place in `pending`, given back once `begin` is through. A request that waits for the users after
/// that has none, `ask` takes one at a time.
fn serve(listener: *Listener, io: Io, stream: Io.net.Stream, slot: usize) void {
    defer stream.close(io);
    tcp.setNoDelay(stream);
    var buffers: [2][stream_buffer_size]u8 = undefined;
    defer secureZero(u8, std.mem.asBytes(&buffers));
    var reader = stream.reader(io, &buffers[0]);
    var writer = stream.writer(io, &buffers[1]);
    var next: Next = .done;
    var outcome: ?Window.Outcome = null;
    defer switch (next) {
        .done => {},
        .session => |*opened| {
            opened.session.deinit();
            opened.peer.deinit();
        },
        .request => |*agreed| {
            if (agreed.*) |*a| a.deinit();
            listener.ask.release(io, Io.Clock.awake.now(io).toMilliseconds(), outcome);
        },
    };
    const begun = deadline.run(io, .fromSeconds(constants.pair_timeout_s), begin, .{ listener, io, &reader.interface, &writer.interface, &next });
    listener.pending.release(io, slot);
    begun catch |e| {
        if (e != error.Canceled) log.info("a connection ended: {t}", .{e});
        return;
    };
    switch (next) {
        .done => {},
        .session => |*opened| listener.hosts.serve(&opened.session, &opened.peer),
        .request => |*agreed| outcome = listener.settle(io, &reader.interface, &writer.interface, &agreed.*.?),
    }
}

/// Hello and kind, then a whole pairing, or what `next` goes on with.
fn begin(listener: *Listener, io: Io, reader: *Io.Reader, writer: *Io.Writer, next: *Next) anyerror!void {
    const hello = try Channel.acceptHello(reader, writer);
    switch (try reader.takeByte()) {
        constants.pair_kind => try listener.pair(io, reader, writer),
        constants.session_kind => {
            var peer: keys.Found = undefined;
            const session = try Session.accept(listener.hosts.gpa, io, reader, writer, listener.own_name, listener.keys_dir, &peer);
            next.* = .{ .session = .{ .session = session, .peer = peer } };
            try next.session.session.awaitPing();
        },
        constants.ask_kind => {
            const free = listener.ask.claim(io, true, Io.Clock.awake.now(io).toMilliseconds());
            if (free) next.* = .{ .request = null };
            var agreed: asking.Agreed = undefined;
            try asking.accept(io, reader, writer, hello, free, listener.own_name, &agreed);
            next.* = .{ .request = agreed };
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

/// Shows the request of a host and waits for both users. Null when this machine ended it by stopping.
fn settle(listener: *Listener, io: Io, reader: *Io.Reader, writer: *Io.Writer, agreed: *asking.Agreed) ?Window.Outcome {
    log.info("host {s} asks to pair, run tachytome to answer, or ./attach.sh for a container", .{agreed.name()});
    listener.ask.show(io, agreed.name(), agreed.number, Io.Clock.awake.now(io).toMilliseconds(), Io.Clock.real.now(io).toSeconds());
    var accepted: ?pairing.Accepted = null;
    defer if (accepted) |*a| a.deinit();
    deadline.run(io, .fromSeconds(constants.ask_window_s), asking.finishDevice, .{ agreed, io, reader, writer, listener.ask, &accepted }) catch |e| {
        if (e == error.Canceled) return null;
        log.info("a pairing request ended: {t}", .{e});
        return .{ .error_kind = asking.errorKind(e, listener.ask, io) };
    };
    listener.store(io, &accepted.?) catch |e| {
        log.info("could not finish a pairing request: {t}", .{e});
        return .{ .error_kind = .failed };
    };
    return .ok(agreed.name());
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

const TestClient = struct {
    stream: Io.net.Stream,
    buffers: [2][64]u8,
    reader: Io.net.Stream.Reader,
    writer: Io.net.Stream.Writer,

    fn connect(client: *TestClient, io: Io, address: Io.net.IpAddress) !void {
        client.stream = try address.connect(io, .{ .mode = .stream });
        client.reader = client.stream.reader(io, &client.buffers[0]);
        client.writer = client.stream.writer(io, &client.buffers[1]);
    }

    /// Whether the listener answers its hello instead of closing.
    fn isAnswered(client: *TestClient) bool {
        _ = Channel.dialHello(&client.reader.interface, &client.writer.interface) catch return false;
        return true;
    }
};

test "connections that never say anything can't pile up, and a new one gets in once they are gone" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var keys_dir = try keys.openDir(io, tmp.dir);
    defer keys_dir.close(io);
    var guests = try Guests.init(gpa, io, tmp.dir);
    defer guests.deinit();
    var hosts = Hosts.init(gpa, io, keys_dir, &guests);
    defer hosts.deinit();
    var window: Window = .{};
    var ask: Ask = .{};
    var listener: Listener = undefined;
    try listener.start(io, 0, &window, &ask, &hosts, keys_dir, "device", @splat(1));
    defer listener.stop(io);

    var idle: [constants.pending_per_address_max]TestClient = undefined;
    for (&idle) |*client| try client.connect(io, .{ .ip4 = .loopback(listener.port()) });
    var refused: TestClient = undefined;
    try refused.connect(io, .{ .ip4 = .loopback(listener.port()) });
    defer refused.stream.close(io);
    try std.testing.expect(!refused.isAnswered());

    for (&idle) |*client| client.stream.close(io);
    var tries: usize = 0;
    while (true) : (tries += 1) {
        var client: TestClient = undefined;
        try client.connect(io, .{ .ip4 = .loopback(listener.port()) });
        defer client.stream.close(io);
        if (client.isAnswered()) break;
        if (tries == 100) return error.StillRefused;
        try io.sleep(.fromMilliseconds(20), .awake);
    }
}

test "a connection over IPv6 is answered too" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var keys_dir = try keys.openDir(io, tmp.dir);
    defer keys_dir.close(io);
    var guests = try Guests.init(gpa, io, tmp.dir);
    defer guests.deinit();
    var hosts = Hosts.init(gpa, io, keys_dir, &guests);
    defer hosts.deinit();
    var window: Window = .{};
    var ask: Ask = .{};
    var listener: Listener = undefined;
    try listener.start(io, 0, &window, &ask, &hosts, keys_dir, "device", @splat(1));
    defer listener.stop(io);
    if (listener.server6 == null) return error.SkipZigTest;

    for ([_]Io.net.IpAddress{ .{ .ip6 = .loopback(listener.port()) }, .{ .ip4 = .loopback(listener.port()) } }) |address| {
        var client: TestClient = undefined;
        try client.connect(io, address);
        defer client.stream.close(io);
        try std.testing.expect(client.isAnswered());
    }
}
