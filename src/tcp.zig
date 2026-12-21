//! Addresses of other daemons as the user types them, and connecting to them.

const std = @import("std");
const builtin = @import("builtin");
const constants = @import("constants.zig");
const log = @import("log.zig");

const Io = std.Io;

/// Connects to the daemon at `text` and stores the stream in `stream.*`. Has no time limit of its own, run it
/// with `deadline.run`; when that times out `stream.*` can still be set and has to be closed.
pub fn connect(io: Io, text: []const u8, stream: *?Io.net.Stream) !void {
    const target = try splitAddress(text);
    if (Io.net.IpAddress.parse(target.host, target.port)) |ip| {
        stream.* = try ip.connect(io, .{ .mode = .stream });
    } else |_| {
        const host = try Io.net.HostName.init(target.host);
        stream.* = try host.connect(io, target.port, .{ .mode = .stream });
    }
    setNoDelay(stream.*.?);
}

/// Turns Nagle's algorithm off, so a small frame never waits for the ack of the one before.
/// std has no way to do it on Windows, where frames are still sent whole and only wait behind an unacked one.
pub fn setNoDelay(stream: Io.net.Stream) void {
    if (builtin.os.tag == .windows) return;
    const on: c_int = 1;
    std.posix.setsockopt(stream.socket.handle, std.posix.IPPROTO.TCP, std.posix.TCP.NODELAY, std.mem.asBytes(&on)) catch |e| {
        log.info("cannot turn Nagle off: {t}", .{e});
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
    try std.testing.expectEqual(23800, parsePort("23800").?);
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
