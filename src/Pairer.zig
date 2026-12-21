//! The host's side of pairing: pairs with one device at a time on its own task, connecting and the exchange
//! each with their own time limit, and stores the key once the device acked it. `poll` from the main loop
//! takes the outcome. Must not move while a pairing runs.

const std = @import("std");
const constants = @import("constants.zig");
const deadline = @import("deadline.zig");
const keys = @import("keys.zig");
const pairing = @import("pairing.zig");
const pairing_file = @import("pairing_file.zig");
const Window = @import("Window.zig");

const Pairer = @This();
const Io = std.Io;
const secureZero = std.crypto.secureZero;

/// Pairing messages are a few hundred bytes at most.
const stream_buffer_size = 1024;

/// `Busy` while another pairing runs, `BadAddress` an address too long to keep, `BadCode` a code that is not
/// `constants.pair_code_digits` digits and so cannot match.
pub const StartError = error{ Busy, BadAddress, BadCode } || Io.ConcurrentError;

/// A finished pairing: `outcome` for `last`, `reason` the error behind a failure, for the log.
pub const Result = struct {
    outcome: Window.Outcome,
    reason: ?anyerror,
};

task: ?Io.Future(void) = null,
done: std.atomic.Value(bool) = .init(false),
keys_dir: Io.Dir = undefined,
own_name: []const u8 = "",
address_buffer: [constants.address_max_bytes]u8 = undefined,
address_length: usize = 0,
code: [Window.code_length]u8 = @splat(0),
result: Result = .{ .outcome = .{ .error_kind = null }, .reason = null },

/// Starts pairing with the device at `device_address` (`host`, `host:port` or `[ipv6]:port`) under `own_name`,
/// which must outlive the pairing, and stores the key in `keys_dir`.
pub fn start(p: *Pairer, io: Io, keys_dir: Io.Dir, own_name: []const u8, device_address: []const u8, code: []const u8) StartError!void {
    if (p.task != null) return error.Busy;
    if (device_address.len > p.address_buffer.len) return error.BadAddress;
    if (code.len != Window.code_length) return error.BadCode;
    for (code) |c| if (!std.ascii.isDigit(c)) return error.BadCode;
    @memcpy(p.address_buffer[0..device_address.len], device_address);
    p.address_length = device_address.len;
    @memcpy(&p.code, code);
    p.keys_dir = keys_dir;
    p.own_name = own_name;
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

/// Cancels a running pairing, which ends it at once, and zeroes the code.
pub fn deinit(p: *Pairer, io: Io) void {
    if (p.task) |*task| task.cancel(io);
    secureZero(u8, &p.code);
    p.* = undefined;
}

fn work(p: *Pairer, io: Io) void {
    p.result = p.pairWith(io);
    secureZero(u8, &p.code);
    p.done.store(true, .release);
}

fn pairWith(p: *Pairer, io: Io) Result {
    var stream: ?Io.net.Stream = null;
    deadline.run(io, .fromSeconds(constants.pair_connect_timeout_s), connect, .{ io, p.address(), &stream }) catch |e| {
        if (stream) |s| s.close(io);
        return failure(.unreachable_host, e);
    };
    defer stream.?.close(io);
    var peer: Window.Outcome = undefined;
    deadline.run(io, .fromSeconds(constants.pair_timeout_s), exchange, .{ p, io, stream.?, &peer }) catch |e| {
        return failure(errorKind(e), e);
    };
    return .{ .outcome = peer, .reason = null };
}

fn exchange(p: *Pairer, io: Io, stream: Io.net.Stream, peer: *Window.Outcome) !void {
    var buffers: [2][stream_buffer_size]u8 = undefined;
    defer secureZero(u8, std.mem.asBytes(&buffers));
    var stream_reader = stream.reader(io, &buffers[0]);
    var stream_writer = stream.writer(io, &buffers[1]);
    var paired = try pairing.dial(io, &stream_reader.interface, &stream_writer.interface, &p.code, p.own_name);
    defer paired.deinit();
    try keys.save(io, p.keys_dir, paired.name(), paired.psk);
    peer.* = .ok(paired.name());
}

fn connect(io: Io, text: []const u8, stream: *?Io.net.Stream) !void {
    const target = try splitAddress(text);
    if (Io.net.IpAddress.parse(target.host, target.port)) |ip| {
        stream.* = try ip.connect(io, .{ .mode = .stream });
    } else |_| {
        const host = try Io.net.HostName.init(target.host);
        stream.* = try host.connect(io, target.port, .{ .mode = .stream });
    }
}

fn failure(kind: pairing_file.Error, reason: anyerror) Result {
    return .{ .outcome = .{ .error_kind = kind }, .reason = reason };
}

fn errorKind(err: anyerror) pairing_file.Error {
    return switch (err) {
        error.Timeout => .unreachable_host,
        error.VersionMismatch => .version,
        error.NotOpen => .not_open,
        error.Busy => .busy,
        error.WrongCode => .wrong_code,
        else => .failed,
    };
}

const Target = struct { host: []const u8, port: u16 };

/// Splits `host`, `host:port`, `[ipv6]` or `[ipv6]:port`; a bare IPv6 address with several colons is all host.
fn splitAddress(text: []const u8) error{BadAddress}!Target {
    if (std.mem.cutPrefix(u8, text, "[")) |rest| {
        const end = std.mem.findScalar(u8, rest, ']') orelse return error.BadAddress;
        const after = rest[end + 1 ..];
        if (after.len == 0) return .{ .host = rest[0..end], .port = constants.default_port };
        const port_text = std.mem.cutPrefix(u8, after, ":") orelse return error.BadAddress;
        return .{ .host = rest[0..end], .port = parsePort(port_text) orelse return error.BadAddress };
    }
    const colon = std.mem.findScalar(u8, text, ':') orelse return .{ .host = text, .port = constants.default_port };
    if (std.mem.findScalarPos(u8, text, colon + 1, ':') != null) return .{ .host = text, .port = constants.default_port };
    return .{ .host = text[0..colon], .port = parsePort(text[colon + 1 ..]) orelse return error.BadAddress };
}

/// A TCP port, 1 to 65535, null for anything else.
pub fn parsePort(text: []const u8) ?u16 {
    for (text) |c| if (!std.ascii.isDigit(c)) return null;
    const value = std.fmt.parseInt(u16, text, 10) catch return null;
    return if (value == 0) null else value;
}

test "ports are 1 to 65535" {
    try std.testing.expectEqual(47231, parsePort("47231").?);
    try std.testing.expectEqual(65535, parsePort("65535").?);
    for ([_][]const u8{ "0", "65536", "", "-1", "+5", "12a", " 80" }) |bad| {
        try std.testing.expectEqual(null, parsePort(bad));
    }
}

test "an address is a host with an optional port" {
    const cases = [_]struct { []const u8, []const u8, u16 }{
        .{ "nas", "nas", constants.default_port },
        .{ "192.168.1.5:5000", "192.168.1.5", 5000 },
        .{ "[::1]:9", "::1", 9 },
        .{ "[fe80::1]", "fe80::1", constants.default_port },
        .{ "fe80::1", "fe80::1", constants.default_port },
    };
    for (cases) |case| {
        const target = try splitAddress(case[0]);
        try std.testing.expectEqualStrings(case[1], target.host);
        try std.testing.expectEqual(case[2], target.port);
    }
    for ([_][]const u8{ "nas:0", "nas:x", "[::1", "[::1]9", "[::1]:" }) |bad| {
        try std.testing.expectError(error.BadAddress, splitAddress(bad));
    }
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
    try p.start(io, tmp.dir, "host", target, "123456");
    try std.testing.expectError(error.Busy, p.start(io, tmp.dir, "host", target, "123456"));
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
    try std.testing.expectError(error.BadCode, p.start(std.testing.io, undefined, "host", "nas", "12345"));
    try std.testing.expectError(error.BadCode, p.start(std.testing.io, undefined, "host", "nas", "12345a"));
}
