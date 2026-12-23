//! The host's side of pairing: pairs with one device at a time on its own task, connecting and the exchange
//! each with their own time limit, and stores the key once the device acked it, unless another device has its name.
//! A device that is paired already keeps the name it has here. `poll` from the main loop takes the outcome. Must not move while a pairing runs.

const std = @import("std");
const Ask = @import("Ask.zig");
const asking = @import("asking.zig");
const constants = @import("constants.zig");
const deadline = @import("deadline.zig");
const keys = @import("keys.zig");
const pairing = @import("pairing.zig");
const pairing_file = @import("pairing_file.zig");
const peer_id = @import("peer_id.zig");
const tcp = @import("tcp.zig");
const Window = @import("Window.zig");

const Pairer = @This();
const Io = std.Io;
const secureZero = std.crypto.secureZero;

/// Pairing messages are a few hundred bytes at most.
const stream_buffer_size = 1024;

/// `Busy` while another pairing runs, `BadAddress` an address too long to keep, `BadCode` a code that is not
/// `constants.pair_code_digits` digits and so cannot match.
pub const StartError = error{ Busy, BadAddress, BadCode } || Io.ConcurrentError;

/// How the two sides know each other: by the code the device shows, or by asking both users, who claimed the request for it.
pub const How = union(enum) {
    code: []const u8,
    ask: *Ask,
};

/// A finished pairing: `outcome` for `last`, `reason` the error behind a failure, for the log.
pub const Result = struct {
    outcome: Window.Outcome,
    reason: ?anyerror,
};

task: ?Io.Future(void) = null,
done: std.atomic.Value(bool) = .init(false),
keys_dir: Io.Dir = undefined,
own_name: []const u8 = "",
own_id: peer_id.Id = undefined,
address_buffer: [constants.address_max_bytes]u8 = undefined,
address_length: usize = 0,
code: [Window.code_length]u8 = @splat(0),
/// Set when the running or latest pairing asks instead of using a code.
ask: ?*Ask = null,
/// The device and its new key when the outcome is `name_taken`, whoever polls that takes it with `takeKept`.
kept: ?pairing.Paired = null,
result: Result = .{ .outcome = .{ .error_kind = null }, .reason = null },

/// Starts pairing with the device at `device_address` (`host`, `host:port` or `[ipv6]:port`) under `own_name`,
/// which must outlive the pairing, and `own_id`, and stores the key in `keys_dir`.
pub fn start(p: *Pairer, io: Io, keys_dir: Io.Dir, own_name: []const u8, own_id: peer_id.Id, device_address: []const u8, how: How) StartError!void {
    if (p.task != null) return error.Busy;
    if (device_address.len > p.address_buffer.len) return error.BadAddress;
    switch (how) {
        .code => |code| {
            if (code.len != Window.code_length) return error.BadCode;
            for (code) |c| if (!std.ascii.isDigit(c)) return error.BadCode;
            @memcpy(&p.code, code);
            p.ask = null;
        },
        .ask => |ask| p.ask = ask,
    }
    @memcpy(p.address_buffer[0..device_address.len], device_address);
    p.address_length = device_address.len;
    p.keys_dir = keys_dir;
    p.own_name = own_name;
    p.own_id = own_id;
    p.done.store(false, .monotonic);
    p.task = io.concurrent(work, .{ p, io }) catch |e| {
        secureZero(u8, &p.code);
        return e;
    };
}

/// The address of the latest pairing.
pub fn address(p: *const Pairer) []const u8 {
    return p.address_buffer[0..p.address_length];
}

/// True while a pairing runs.
pub fn isRunning(p: *const Pairer) bool {
    return p.task != null;
}

/// Call every tick. The result of a pairing that ended since, null while one runs or none did.
pub fn poll(p: *Pairer, io: Io) ?Result {
    if (p.task == null or !p.done.load(.acquire)) return null;
    p.task.?.await(io);
    p.task = null;
    return p.result;
}

/// The device whose key wasn't stored because its name has one, null if there is none. The caller calls `deinit`.
pub fn takeKept(p: *Pairer) ?pairing.Paired {
    const paired = p.kept;
    p.zeroKept();
    return paired;
}

/// Cancels a running pairing, which ends it at once, and zeroes the code.
pub fn deinit(p: *Pairer, io: Io) void {
    if (p.task) |*task| task.cancel(io);
    secureZero(u8, &p.code);
    p.zeroKept();
    p.* = undefined;
}

fn zeroKept(p: *Pairer) void {
    if (p.kept) |*paired| paired.deinit();
    p.kept = null;
}

fn work(p: *Pairer, io: Io) void {
    p.result = p.pairWith(io);
    secureZero(u8, &p.code);
    p.done.store(true, .release);
}

fn pairWith(p: *Pairer, io: Io) Result {
    var stream: ?Io.net.Stream = null;
    deadline.run(io, .fromSeconds(constants.pair_connect_timeout_s), tcp.connect, .{ io, p.address(), &stream }) catch |e| {
        if (stream) |s| s.close(io);
        return failure(.unreachable_host, e);
    };
    defer stream.?.close(io);
    var peer: Window.Outcome = undefined;
    if (p.ask) |ask| return p.askWith(io, stream.?, ask);
    deadline.run(io, .fromSeconds(constants.pair_timeout_s), exchange, .{ p, io, stream.?, &peer }) catch |e| {
        p.zeroKept();
        return failure(errorKind(e), e);
    };
    return .{ .outcome = peer, .reason = null };
}

fn exchange(p: *Pairer, io: Io, stream: Io.net.Stream, peer: *Window.Outcome) !void {
    var buffers: [2][stream_buffer_size]u8 = undefined;
    defer secureZero(u8, std.mem.asBytes(&buffers));
    var stream_reader = stream.reader(io, &buffers[0]);
    var stream_writer = stream.writer(io, &buffers[1]);
    var paired = try pairing.dial(io, &stream_reader.interface, &stream_writer.interface, &p.code, p.own_name, p.own_id);
    defer paired.deinit();
    try p.store(io, &paired, peer);
}

/// Agrees on a number with the device, then waits for both users.
fn askWith(p: *Pairer, io: Io, stream: Io.net.Stream, ask: *Ask) Result {
    var buffers: [2][stream_buffer_size]u8 = undefined;
    defer secureZero(u8, std.mem.asBytes(&buffers));
    var stream_reader = stream.reader(io, &buffers[0]);
    var stream_writer = stream.writer(io, &buffers[1]);
    const reader = &stream_reader.interface;
    const writer = &stream_writer.interface;
    var agreed: asking.Agreed = undefined;
    deadline.run(io, .fromSeconds(constants.pair_timeout_s), asking.dial, .{ io, reader, writer, p.own_name, &agreed }) catch |e| return failure(errorKind(e), e);
    defer agreed.deinit();
    ask.show(io, agreed.name(), agreed.number, Io.Clock.awake.now(io).toMilliseconds(), Io.Clock.real.now(io).toSeconds());
    var paired: ?pairing.Paired = null;
    defer if (paired) |*found| found.deinit();
    deadline.run(io, .fromSeconds(constants.ask_window_s), asking.finishHost, .{ &agreed, io, reader, writer, ask, p.own_id, &paired }) catch |e| return failure(asking.errorKind(e, ask, io), e);
    var peer: Window.Outcome = undefined;
    p.store(io, &paired.?, &peer) catch |e| {
        p.zeroKept();
        return failure(.failed, e);
    };
    return .{ .outcome = peer, .reason = null };
}

/// Stores the key under the name the device has here, or in `kept` if another one has its name.
fn store(p: *Pairer, io: Io, paired: *const pairing.Paired, peer: *Window.Outcome) !void {
    if (try keys.findPeer(io, p.keys_dir, paired.id)) |found| {
        var known = found;
        defer known.deinit();
        peer.* = .ok(known.name());
        return keys.savePaired(io, p.keys_dir, known.name(), paired);
    }
    peer.* = .ok(paired.name());
    if (try hasKey(io, p.keys_dir, paired.name())) {
        p.kept = paired.*;
        peer.error_kind = .name_taken;
        return;
    }
    try keys.savePaired(io, p.keys_dir, paired.name(), paired);
}

/// A key file that can't be used doesn't count.
fn hasKey(io: Io, keys_dir: Io.Dir, name: []const u8) !bool {
    var psk = (keys.load(io, keys_dir, name) catch |e| switch (e) {
        error.BadKey => return false,
        else => return e,
    }) orelse return false;
    secureZero(u8, &psk);
    return true;
}

fn failure(kind: pairing_file.Error, reason: anyerror) Result {
    return .{ .outcome = .{ .error_kind = kind }, .reason = reason };
}

fn errorKind(err: anyerror) pairing_file.Error {
    return switch (err) {
        error.Timeout => .unreachable_host,
        error.PeerTooOld => .too_old,
        error.PeerTooNew => .too_new,
        error.NotOpen => .not_open,
        error.Busy => .busy,
        error.WrongCode => .wrong_code,
        else => .failed,
    };
}

test "a refused connection is unreachable at once" {
    const io = std.testing.io;
    const free: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try free.listen(io, .{});
    const port_number = server.socket.address.getPort();
    server.deinit(io);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var p: Pairer = .{};
    defer p.deinit(io);
    var address_buf: [32]u8 = undefined;
    const target = try std.fmt.bufPrint(&address_buf, "127.0.0.1:{d}", .{port_number});
    const started = Io.Clock.awake.now(io).toMilliseconds();
    try p.start(io, tmp.dir, "host", @splat(1), target, .{ .code = "123456" });
    try std.testing.expectError(error.Busy, p.start(io, tmp.dir, "host", @splat(1), target, .{ .code = "123456" }));
    const result = while (true) {
        if (p.poll(io)) |r| break r;
        try io.sleep(.fromMilliseconds(5), .awake);
    };
    try std.testing.expect(Io.Clock.awake.now(io).toMilliseconds() - started < 5000);
    try std.testing.expectEqual(.unreachable_host, result.outcome.error_kind.?);
    try std.testing.expect(!p.isRunning());
}

test "a code that cannot match is refused before dialing" {
    var p: Pairer = .{};
    defer p.deinit(std.testing.io);
    try std.testing.expectError(error.BadCode, p.start(std.testing.io, undefined, "host", @splat(1), "nas", .{ .code = "12345" }));
    try std.testing.expectError(error.BadCode, p.start(std.testing.io, undefined, "host", @splat(1), "nas", .{ .code = "12345a" }));
}
