//! An encrypted connection between two daemons over any reader and writer pair.
//! Version exchange, the Noise handshake, then length prefixed ChaCha20-Poly1305 frames.
//! Every error from `dial`, `accept`, `send` and `receive` means the connection must be closed.

const std = @import("std");
const constants = @import("constants.zig");
const Noise = @import("Noise.zig");

const Channel = @This();

/// Size of the scratch buffer the caller hands to `dial` and `accept`, one ciphertext frame.
pub const scratch_length = constants.frame_max_bytes + Noise.tag_length;

const magic = constants.wire_magic;
const hello_length = magic.len + 2;
const length_prefix = u32;
const no_ad = "";

/// What the version exchange and the framing can fail with, besides reader, writer and Noise errors.
pub const Error = error{
    BadMagic,
    VersionMismatch,
    BadFrameLength,
    FrameTooLarge,
    BufferTooSmall,
};

reader: *std.Io.Reader,
writer: *std.Io.Writer,
scratch: []u8,
transport: Noise.Transport,

/// Connects as the dialer: sends the version first, then starts the handshake as initiator.
/// `scratch` must be at least `scratch_length` bytes and outlive the channel.
pub fn dial(
    io: std.Io,
    reader: *std.Io.Reader,
    writer: *std.Io.Writer,
    scratch: []u8,
    prologue: []const u8,
    psk: [Noise.psk_length]u8,
) !Channel {
    return dialVersion(io, reader, writer, scratch, prologue, psk, constants.protocol_version);
}

/// Connects as the listener: answers the dialer's version with its own, then runs the handshake as responder.
/// `scratch` must be at least `scratch_length` bytes and outlive the channel.
pub fn accept(
    io: std.Io,
    reader: *std.Io.Reader,
    writer: *std.Io.Writer,
    scratch: []u8,
    prologue: []const u8,
    psk: [Noise.psk_length]u8,
) !Channel {
    return acceptVersion(io, reader, writer, scratch, prologue, psk, constants.protocol_version);
}

/// Encrypts `plaintext` (at most `constants.frame_max_bytes`) into one frame and flushes it.
pub fn send(ch: *Channel, plaintext: []const u8) !void {
    if (plaintext.len > constants.frame_max_bytes) return error.FrameTooLarge;
    const len = try ch.transport.send.encrypt(no_ad, plaintext, ch.scratch);
    try ch.writer.writeInt(length_prefix, @intCast(len), .little);
    try ch.writer.writeAll(ch.scratch[0..len]);
    try ch.writer.flush();
}

/// Reads and decrypts the next frame into `buffer` and returns the plaintext slice of it.
/// A `buffer` shorter than `constants.frame_max_bytes` can fail with `BufferTooSmall`.
pub fn receive(ch: *Channel, buffer: []u8) ![]u8 {
    const len = try ch.reader.takeInt(length_prefix, .little);
    if (len < Noise.tag_length or len > scratch_length) return error.BadFrameLength;
    if (buffer.len < len - Noise.tag_length) return error.BufferTooSmall;
    try ch.reader.readSliceAll(ch.scratch[0..len]);
    const plain_len = try ch.transport.receive.decrypt(no_ad, ch.scratch[0..len], buffer);
    return buffer[0..plain_len];
}

/// Zeroes the keys.
pub fn deinit(ch: *Channel) void {
    ch.transport.deinit();
}

fn dialVersion(
    io: std.Io,
    reader: *std.Io.Reader,
    writer: *std.Io.Writer,
    scratch: []u8,
    prologue: []const u8,
    psk: [Noise.psk_length]u8,
    version: u16,
) !Channel {
    if (scratch.len < scratch_length) return error.BufferTooSmall;
    try dialHelloVersion(reader, writer, version);
    var hs = Noise.init(io, .initiator, prologue, psk);
    defer hs.deinit();
    try writeHandshake(&hs, writer, scratch);
    try readHandshake(&hs, reader, scratch);
    return .{ .reader = reader, .writer = writer, .scratch = scratch, .transport = try hs.split() };
}

fn acceptVersion(
    io: std.Io,
    reader: *std.Io.Reader,
    writer: *std.Io.Writer,
    scratch: []u8,
    prologue: []const u8,
    psk: [Noise.psk_length]u8,
    version: u16,
) !Channel {
    if (scratch.len < scratch_length) return error.BufferTooSmall;
    try acceptHelloVersion(reader, writer, version);
    var hs = Noise.init(io, .responder, prologue, psk);
    defer hs.deinit();
    try readHandshake(&hs, reader, scratch);
    try writeHandshake(&hs, writer, scratch);
    return .{ .reader = reader, .writer = writer, .scratch = scratch, .transport = try hs.split() };
}

/// The dialer's version exchange that starts every connection, before a session or a pairing.
pub fn dialHello(reader: *std.Io.Reader, writer: *std.Io.Writer) !void {
    return dialHelloVersion(reader, writer, constants.protocol_version);
}

/// The listener's version exchange, it answers with its own version before comparing.
pub fn acceptHello(reader: *std.Io.Reader, writer: *std.Io.Writer) !void {
    return acceptHelloVersion(reader, writer, constants.protocol_version);
}

fn dialHelloVersion(reader: *std.Io.Reader, writer: *std.Io.Writer, version: u16) !void {
    try writeHello(writer, version);
    if (try readHello(reader) != version) return error.VersionMismatch;
}

fn acceptHelloVersion(reader: *std.Io.Reader, writer: *std.Io.Writer, version: u16) !void {
    const peer_version = try readHello(reader);
    // Answer before comparing, so a dialer with another version learns ours.
    try writeHello(writer, version);
    if (peer_version != version) return error.VersionMismatch;
}

fn writeHello(writer: *std.Io.Writer, version: u16) !void {
    try writer.writeAll(magic);
    try writer.writeInt(u16, version, .little);
    try writer.flush();
}

fn readHello(reader: *std.Io.Reader) !u16 {
    const hello = try reader.takeArray(hello_length);
    if (!std.mem.eql(u8, hello[0..magic.len], magic)) return error.BadMagic;
    return std.mem.readInt(u16, hello[magic.len..][0..2], .little);
}

fn writeHandshake(hs: *Noise, writer: *std.Io.Writer, scratch: []u8) !void {
    const len = try hs.writeMessage("", scratch);
    try writer.writeInt(length_prefix, @intCast(len), .little);
    try writer.writeAll(scratch[0..len]);
    try writer.flush();
}

fn readHandshake(hs: *Noise, reader: *std.Io.Reader, scratch: []u8) !void {
    const len = try reader.takeInt(length_prefix, .little);
    if (len > Noise.max_message_length) return error.BadFrameLength;
    try reader.readSliceAll(scratch[0..len]);
    // The handshake carries no payload, the scratch bytes after the message are free for the empty one.
    _ = try hs.readMessage(scratch[0..len], scratch[len..]);
}

const test_psk: [Noise.psk_length]u8 = @splat(7);
const test_prologue = "host|device";

const Link = struct {
    io: std.Io,
    server: std.Io.net.Server,
    client_stream: std.Io.net.Stream,
    server_stream: std.Io.net.Stream,
    client_reader: std.Io.net.Stream.Reader,
    client_writer: std.Io.net.Stream.Writer,
    server_reader: std.Io.net.Stream.Reader,
    server_writer: std.Io.net.Stream.Writer,
    client_buffers: [2][4096]u8,
    server_buffers: [2][4096]u8,
    client_scratch: []u8,
    server_scratch: []u8,
    client_closed: bool,
    server_closed: bool,

    fn start(link: *Link) !void {
        const io = std.testing.io;
        const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        link.io = io;
        link.server = try address.listen(io, .{});
        errdefer link.server.deinit(io);
        const target: std.Io.net.IpAddress = .{ .ip4 = .loopback(link.server.socket.address.getPort()) };
        link.client_stream = try target.connect(io, .{ .mode = .stream });
        errdefer link.client_stream.close(io);
        link.server_stream = try link.server.accept(io);
        link.client_reader = link.client_stream.reader(io, &link.client_buffers[0]);
        link.client_writer = link.client_stream.writer(io, &link.client_buffers[1]);
        link.server_reader = link.server_stream.reader(io, &link.server_buffers[0]);
        link.server_writer = link.server_stream.writer(io, &link.server_buffers[1]);
        link.client_scratch = try std.testing.allocator.alloc(u8, scratch_length);
        link.server_scratch = try std.testing.allocator.alloc(u8, scratch_length);
        link.client_closed = false;
        link.server_closed = false;
    }

    fn closeClient(link: *Link) void {
        if (!link.client_closed) link.client_stream.close(link.io);
        link.client_closed = true;
    }

    fn closeServer(link: *Link) void {
        if (!link.server_closed) link.server_stream.close(link.io);
        link.server_closed = true;
    }

    fn deinit(link: *Link) void {
        link.closeClient();
        link.closeServer();
        link.server.deinit(link.io);
        std.testing.allocator.free(link.client_scratch);
        std.testing.allocator.free(link.server_scratch);
    }

    fn dial(link: *Link) !Channel {
        return Channel.dial(link.io, &link.client_reader.interface, &link.client_writer.interface, link.client_scratch, test_prologue, test_psk);
    }

    fn accept(link: *Link) !Channel {
        return Channel.accept(link.io, &link.server_reader.interface, &link.server_writer.interface, link.server_scratch, test_prologue, test_psk);
    }
};

const Echo = struct {
    link: *Link,
    buffer: []u8,
    close_after_handshake: bool = false,
    err: ?anyerror = null,
    frames: usize = 0,

    fn run(echo: *Echo) void {
        echo.serve() catch |err| {
            echo.err = err;
        };
    }

    fn serve(echo: *Echo) !void {
        var ch = try echo.link.accept();
        defer ch.deinit();
        if (echo.close_after_handshake) return echo.link.closeServer();
        while (true) {
            const message = try ch.receive(echo.buffer);
            try ch.send(message);
            echo.frames += 1;
        }
    }
};

fn startEcho(link: *Link, echo: *Echo, close_after_handshake: bool) !std.Thread {
    echo.* = .{ .link = link, .close_after_handshake = close_after_handshake, .buffer = try std.testing.allocator.alloc(u8, constants.frame_max_bytes) };
    return std.Thread.spawn(.{}, Echo.run, .{echo});
}

fn stopEcho(link: *Link, echo: *Echo, thread: std.Thread) void {
    link.closeClient();
    thread.join();
    std.testing.allocator.free(echo.buffer);
}

fn helloBytes(version: u16) [hello_length]u8 {
    var bytes: [hello_length]u8 = undefined;
    @memcpy(bytes[0..magic.len], magic);
    std.mem.writeInt(u16, bytes[magic.len..][0..2], version, .little);
    return bytes;
}

fn memoryChannels(
    out_a: *std.Io.Writer,
    out_b: *std.Io.Writer,
    scratch_a: []u8,
    scratch_b: []u8,
    in_a: *std.Io.Reader,
    in_b: *std.Io.Reader,
) !struct { Channel, Channel } {
    var a = Noise.init(std.testing.io, .initiator, test_prologue, test_psk);
    var b = Noise.init(std.testing.io, .responder, test_prologue, test_psk);
    var buffer: [Noise.max_message_length]u8 = undefined;
    var payload: [8]u8 = undefined;
    var len = try a.writeMessage("", &buffer);
    _ = try b.readMessage(buffer[0..len], &payload);
    len = try b.writeMessage("", &buffer);
    _ = try a.readMessage(buffer[0..len], &payload);
    return .{
        .{ .reader = in_a, .writer = out_a, .scratch = scratch_a, .transport = try a.split() },
        .{ .reader = in_b, .writer = out_b, .scratch = scratch_b, .transport = try b.split() },
    };
}

test "a dialer and a listener with the same version agree" {
    var link: Link = undefined;
    try link.start();
    defer link.deinit();
    var echo: Echo = undefined;
    const thread = try startEcho(&link, &echo, false);
    var ch = try link.dial();
    defer ch.deinit();
    stopEcho(&link, &echo, thread);
    try std.testing.expectEqual(error.EndOfStream, echo.err.?);
}

test "a listener with another version answers first and both ends report a mismatch" {
    var scratch: [scratch_length]u8 = undefined;
    const dialer_hello = helloBytes(2);
    var reader: std.Io.Reader = .fixed(&dialer_hello);
    var out: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&out);
    const result = acceptVersion(std.testing.io, &reader, &writer, &scratch, test_prologue, test_psk, 1);
    try std.testing.expectError(error.VersionMismatch, result);
    try std.testing.expectEqualSlices(u8, &helloBytes(1), writer.buffered());

    const listener_hello = helloBytes(1);
    var reader2: std.Io.Reader = .fixed(&listener_hello);
    var writer2: std.Io.Writer = .fixed(&out);
    const result2 = dialVersion(std.testing.io, &reader2, &writer2, &scratch, test_prologue, test_psk, 2);
    try std.testing.expectError(error.VersionMismatch, result2);
    try std.testing.expectEqualSlices(u8, &helloBytes(2), writer2.buffered());
}

test "a connection that does not start with the magic is refused" {
    var scratch: [scratch_length]u8 = undefined;
    var bad = helloBytes(1);
    bad[0] = 'T';
    var reader: std.Io.Reader = .fixed(&bad);
    var out: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&out);
    try std.testing.expectError(error.BadMagic, accept(std.testing.io, &reader, &writer, &scratch, test_prologue, test_psk));
    try std.testing.expectEqual(0, writer.buffered().len);
    var reader2: std.Io.Reader = .fixed(&bad);
    try std.testing.expectError(error.BadMagic, dial(std.testing.io, &reader2, &writer, &scratch, test_prologue, test_psk));
}

test "frames round trip both ways including empty and full size ones" {
    var link: Link = undefined;
    try link.start();
    defer link.deinit();
    var echo: Echo = undefined;
    const thread = try startEcho(&link, &echo, false);
    var ch = try link.dial();
    defer ch.deinit();
    const received = try std.testing.allocator.alloc(u8, constants.frame_max_bytes);
    defer std.testing.allocator.free(received);
    const full = try std.testing.allocator.alloc(u8, constants.frame_max_bytes);
    defer std.testing.allocator.free(full);
    for (full, 0..) |*byte, i| byte.* = @truncate(i *% 31);
    for ([_][]const u8{ "hello", "", full }) |message| {
        try ch.send(message);
        try std.testing.expectEqualSlices(u8, message, try ch.receive(received));
    }
    const too_big = try std.testing.allocator.alloc(u8, constants.frame_max_bytes + 1);
    defer std.testing.allocator.free(too_big);
    try std.testing.expectError(error.FrameTooLarge, ch.send(too_big));
    stopEcho(&link, &echo, thread);
    try std.testing.expectEqual(3, echo.frames);
}

fn sendRaw(ch: *Channel, plaintext: []const u8, flip: ?usize) ![]const u8 {
    const len = try ch.transport.send.encrypt(no_ad, plaintext, ch.scratch);
    if (flip) |i| ch.scratch[i] ^= 1;
    try ch.writer.writeInt(length_prefix, @intCast(len), .little);
    try ch.writer.writeAll(ch.scratch[0..len]);
    try ch.writer.flush();
    return ch.scratch[0..len];
}

test "a frame with one flipped byte fails to decrypt" {
    var link: Link = undefined;
    try link.start();
    defer link.deinit();
    var echo: Echo = undefined;
    const thread = try startEcho(&link, &echo, false);
    var ch = try link.dial();
    defer ch.deinit();
    _ = try sendRaw(&ch, "secret", 2);
    stopEcho(&link, &echo, thread);
    try std.testing.expectEqual(error.AuthenticationFailed, echo.err.?);
    try std.testing.expectEqual(0, echo.frames);
}

test "a replayed frame fails the second time" {
    var link: Link = undefined;
    try link.start();
    defer link.deinit();
    var echo: Echo = undefined;
    const thread = try startEcho(&link, &echo, false);
    var ch = try link.dial();
    defer ch.deinit();
    const frame = try sendRaw(&ch, "once", null);
    try ch.writer.writeInt(length_prefix, @intCast(frame.len), .little);
    try ch.writer.writeAll(frame);
    try ch.writer.flush();
    stopEcho(&link, &echo, thread);
    try std.testing.expectEqual(error.AuthenticationFailed, echo.err.?);
    try std.testing.expectEqual(1, echo.frames);
}

test "an oversized or undersized length fails without reading a body" {
    for ([_]u32{ scratch_length + 1, Noise.tag_length - 1 }) |bad_length| {
        var link: Link = undefined;
        try link.start();
        defer link.deinit();
        var echo: Echo = undefined;
        const thread = try startEcho(&link, &echo, false);
        var ch = try link.dial();
        defer ch.deinit();
        try ch.writer.writeInt(length_prefix, bad_length, .little);
        try ch.writer.flush();
        // No body follows, so only a check on the length alone gives BadFrameLength instead of EndOfStream.
        stopEcho(&link, &echo, thread);
        try std.testing.expectEqual(error.BadFrameLength, echo.err.?);
    }
}

test "two frames with the same plaintext have different ciphertexts" {
    var scratch_a: [scratch_length]u8 = undefined;
    var scratch_b: [scratch_length]u8 = undefined;
    var wire_a: [128]u8 = undefined;
    var wire_b: [128]u8 = undefined;
    var out_a: std.Io.Writer = .fixed(&wire_a);
    var out_b: std.Io.Writer = .fixed(&wire_b);
    var in_a: std.Io.Reader = .fixed("");
    var in_b: std.Io.Reader = .fixed("");
    var a, var b = try memoryChannels(&out_a, &out_b, &scratch_a, &scratch_b, &in_a, &in_b);
    defer a.deinit();
    defer b.deinit();
    try a.send("same");
    try a.send("same");
    const frame_size = 4 + "same".len + Noise.tag_length;
    const sent = out_a.buffered();
    try std.testing.expectEqual(2 * frame_size, sent.len);
    try std.testing.expect(!std.mem.eql(u8, sent[0..frame_size], sent[frame_size..]));
}

test "a peer that closed makes send fail with an error instead of killing the process" {
    var link: Link = undefined;
    try link.start();
    defer link.deinit();
    var echo: Echo = undefined;
    const thread = try startEcho(&link, &echo, true);
    var ch = try link.dial();
    defer ch.deinit();
    thread.join();
    std.testing.allocator.free(echo.buffer);
    const chunk: [64 * 1024]u8 = @splat(1);
    var failed = false;
    for (0..1000) |_| {
        ch.send(&chunk) catch {
            failed = true;
            break;
        };
    }
    try std.testing.expect(failed);
}
