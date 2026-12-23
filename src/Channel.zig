//! An encrypted connection between two daemons over any reader and writer pair.
//! Version exchange, the Noise handshake, then length prefixed ChaCha20-Poly1305 frames.
//! Every error from the functions here means the connection must be closed.

const std = @import("std");
const constants = @import("constants.zig");
const Noise = @import("Noise.zig");

const Channel = @This();

/// Size of the scratch buffer the caller hands to `initiate` and `respond`, one ciphertext frame per direction,
/// so one task can `send` while another waits in `receive`.
pub const scratch_length = 2 * frame_scratch_length;
const frame_scratch_length = constants.frame_max_bytes + Noise.tag_length;

const magic = constants.wire_magic;
const hello_length = magic.len + 2;

/// The wire versions a daemon speaks.
pub const Range = struct {
    oldest: u16 = constants.oldest_protocol_version,
    newest: u16 = constants.protocol_version,
};

/// The versions both sides said.
pub const Hello = struct {
    dialer: u16,
    listener: u16,

    /// The one both speak.
    pub fn common(hello: Hello) u16 {
        return @min(hello.dialer, hello.listener);
    }

    /// Call it with an error of the dialer's first read after the hello: a newer listener that doesn't speak our
    /// version anymore closes right then.
    pub fn explain(hello: Hello, err: anytype) (@TypeOf(err) || Error) {
        const is_closed = switch (@as(anyerror, err)) {
            error.EndOfStream, error.ReadFailed => true,
            else => false,
        };
        return if (is_closed and hello.listener > hello.dialer) error.PeerTooNew else err;
    }

    /// What was sent, the dialer's first, for a transcript.
    pub fn bytes(hello: Hello) [2 * hello_length]u8 {
        return helloBytes(hello.dialer) ++ helloBytes(hello.listener);
    }
};

const length_prefix = u32;
const no_ad = "";

/// What the version exchange and the framing can fail with, besides reader, writer and Noise errors.
pub const Error = error{
    BadMagic,
    /// It doesn't speak any version this one does.
    PeerTooOld,
    PeerTooNew,
    BadFrameLength,
    FrameTooLarge,
    BufferTooSmall,
};

reader: *std.Io.Reader,
writer: *std.Io.Writer,
send_scratch: []u8,
receive_scratch: []u8,
transport: Noise.Transport,

/// The dialer's side of the handshake, once `dialHello` and whatever names the key are through.
/// `scratch` must be at least `scratch_length` bytes and outlive the channel.
pub fn initiate(
    io: std.Io,
    reader: *std.Io.Reader,
    writer: *std.Io.Writer,
    scratch: []u8,
    prologue: []const u8,
    psk: [Noise.psk_length]u8,
) !Channel {
    if (scratch.len < scratch_length) return error.BufferTooSmall;
    var hs = Noise.init(io, .initiator, prologue, psk);
    defer hs.deinit();
    try writeHandshake(&hs, writer, scratch);
    try readHandshake(&hs, reader, scratch);
    return open(&hs, reader, writer, scratch);
}

/// The listener's side of the handshake, see `initiate`.
pub fn respond(
    io: std.Io,
    reader: *std.Io.Reader,
    writer: *std.Io.Writer,
    scratch: []u8,
    prologue: []const u8,
    psk: [Noise.psk_length]u8,
) !Channel {
    if (scratch.len < scratch_length) return error.BufferTooSmall;
    var hs = Noise.init(io, .responder, prologue, psk);
    defer hs.deinit();
    try readHandshake(&hs, reader, scratch);
    try writeHandshake(&hs, writer, scratch);
    return open(&hs, reader, writer, scratch);
}

fn open(hs: *Noise, reader: *std.Io.Reader, writer: *std.Io.Writer, scratch: []u8) !Channel {
    return .{
        .reader = reader,
        .writer = writer,
        .send_scratch = scratch[0..frame_scratch_length],
        .receive_scratch = scratch[frame_scratch_length..scratch_length],
        .transport = try hs.split(),
    };
}

/// Encrypts `plaintext` (at most `constants.frame_max_bytes`) into one frame and flushes it.
/// Two tasks must not send at once.
pub fn send(ch: *Channel, plaintext: []const u8) !void {
    if (plaintext.len > constants.frame_max_bytes) return error.FrameTooLarge;
    const len = try ch.transport.send.encrypt(no_ad, plaintext, ch.send_scratch);
    try ch.writer.writeInt(length_prefix, @intCast(len), .little);
    try ch.writer.writeAll(ch.send_scratch[0..len]);
    try ch.writer.flush();
}

/// Reads and decrypts the next frame into `buffer` and returns the plaintext slice of it.
/// A `buffer` shorter than `constants.frame_max_bytes` can fail with `BufferTooSmall`.
pub fn receive(ch: *Channel, buffer: []u8) ![]u8 {
    const len = try ch.reader.takeInt(length_prefix, .little);
    if (len < Noise.tag_length or len > frame_scratch_length) return error.BadFrameLength;
    if (buffer.len < len - Noise.tag_length) return error.BufferTooSmall;
    try ch.reader.readSliceAll(ch.receive_scratch[0..len]);
    const plain_len = try ch.transport.receive.decrypt(no_ad, ch.receive_scratch[0..len], buffer);
    return buffer[0..plain_len];
}

/// Zeroes the keys.
pub fn deinit(ch: *Channel) void {
    ch.transport.deinit();
}

/// The dialer's version exchange that starts every connection, before a session or a pairing.
pub fn dialHello(reader: *std.Io.Reader, writer: *std.Io.Writer) !Hello {
    return dialHelloVersion(reader, writer, .{});
}

/// The listener's version exchange, it answers with its own version before comparing.
pub fn acceptHello(reader: *std.Io.Reader, writer: *std.Io.Writer) !Hello {
    return acceptHelloVersion(reader, writer, .{});
}

fn dialHelloVersion(reader: *std.Io.Reader, writer: *std.Io.Writer, own: Range) !Hello {
    try writeHello(writer, own.newest);
    const listener = try readHello(reader);
    if (listener < own.oldest) return error.PeerTooOld;
    return .{ .dialer = own.newest, .listener = listener };
}

fn acceptHelloVersion(reader: *std.Io.Reader, writer: *std.Io.Writer, own: Range) !Hello {
    const dialer = try readHello(reader);
    // Answer before comparing, so a dialer that is too old learns why.
    try writeHello(writer, own.newest);
    if (dialer < own.oldest) return error.PeerTooOld;
    return .{ .dialer = dialer, .listener = own.newest };
}

fn writeHello(writer: *std.Io.Writer, version: u16) !void {
    try writer.writeAll(&helloBytes(version));
    try writer.flush();
}

/// What a side whose newest version is `version` sends first.
pub fn helloBytes(version: u16) [hello_length]u8 {
    return (magic ++ std.mem.toBytes(std.mem.nativeToLittle(u16, version))).*;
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
        _ = try dialHello(&link.client_reader.interface, &link.client_writer.interface);
        return initiate(link.io, &link.client_reader.interface, &link.client_writer.interface, link.client_scratch, test_prologue, test_psk);
    }

    fn accept(link: *Link) !Channel {
        _ = try acceptHello(&link.server_reader.interface, &link.server_writer.interface);
        return respond(link.io, &link.server_reader.interface, &link.server_writer.interface, link.server_scratch, test_prologue, test_psk);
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
        .{ .reader = in_a, .writer = out_a, .send_scratch = scratch_a[0..frame_scratch_length], .receive_scratch = scratch_a[frame_scratch_length..], .transport = try a.split() },
        .{ .reader = in_b, .writer = out_b, .send_scratch = scratch_b[0..frame_scratch_length], .receive_scratch = scratch_b[frame_scratch_length..], .transport = try b.split() },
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

test "two versions meet at the older one, one that is too old is told" {
    const cases = [_]struct { dialer: Range, listener: Range, common: ?u16 }{
        .{ .dialer = .{ .oldest = 1, .newest = 1 }, .listener = .{ .oldest = 1, .newest = 3 }, .common = 1 },
        .{ .dialer = .{ .oldest = 2, .newest = 4 }, .listener = .{ .oldest = 1, .newest = 3 }, .common = 3 },
        .{ .dialer = .{ .oldest = 1, .newest = 1 }, .listener = .{ .oldest = 2, .newest = 3 }, .common = null },
        .{ .dialer = .{ .oldest = 2, .newest = 3 }, .listener = .{ .oldest = 1, .newest = 1 }, .common = null },
    };
    for (cases) |case| {
        const dialer_hello = helloBytes(case.dialer.newest);
        const listener_hello = helloBytes(case.listener.newest);
        var out: [64]u8 = undefined;
        var reader: std.Io.Reader = .fixed(&dialer_hello);
        var writer: std.Io.Writer = .fixed(&out);
        const accepted = acceptHelloVersion(&reader, &writer, case.listener);
        try std.testing.expectEqualSlices(u8, &listener_hello, writer.buffered());
        reader = .fixed(&listener_hello);
        writer = .fixed(&out);
        const dialed = dialHelloVersion(&reader, &writer, case.dialer);
        try std.testing.expectEqualSlices(u8, &dialer_hello, writer.buffered());
        if (case.common) |common| {
            try std.testing.expectEqual(common, (try accepted).common());
            try std.testing.expectEqualSlices(u8, &(try accepted).bytes(), &(try dialed).bytes());
        } else if (case.dialer.newest < case.listener.newest) {
            try std.testing.expectError(error.PeerTooOld, accepted);
            const hello = try dialed;
            try std.testing.expectEqual(error.PeerTooNew, hello.explain(error.EndOfStream));
            try std.testing.expectEqual(error.Canceled, hello.explain(error.Canceled));
        } else {
            try std.testing.expectError(error.PeerTooOld, dialed);
        }
    }
    const same: Hello = .{ .dialer = 1, .listener = 1 };
    try std.testing.expectEqual(error.EndOfStream, same.explain(error.EndOfStream));
}

test "a connection that does not start with the magic is refused" {
    var bad = helloBytes(1);
    bad[0] = 'T';
    var reader: std.Io.Reader = .fixed(&bad);
    var out: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&out);
    try std.testing.expectError(error.BadMagic, acceptHello(&reader, &writer));
    try std.testing.expectEqual(0, writer.buffered().len);
    var reader2: std.Io.Reader = .fixed(&bad);
    try std.testing.expectError(error.BadMagic, dialHello(&reader2, &writer));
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
    const len = try ch.transport.send.encrypt(no_ad, plaintext, ch.send_scratch);
    if (flip) |i| ch.send_scratch[i] ^= 1;
    try ch.writer.writeInt(length_prefix, @intCast(len), .little);
    try ch.writer.writeAll(ch.send_scratch[0..len]);
    try ch.writer.flush();
    return ch.send_scratch[0..len];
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
    for ([_]u32{ frame_scratch_length + 1, Noise.tag_length - 1 }) |bad_length| {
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
