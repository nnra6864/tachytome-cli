//! The pairing exchange of "Pairing" in doc/DESIGN.md over any reader and writer pair: CPace with
//! the device's code, then the host sends a fresh PSK and its id sealed under the CPace key and the device
//! answers with its own id once it stored them. Every error means the connection must be closed, timeouts are the caller's.

const std = @import("std");
const constants = @import("constants.zig");
const Channel = @import("Channel.zig");
const CPace = @import("CPace.zig");
const Noise = @import("Noise.zig");
const peer_id = @import("peer_id.zig");

const Sha512 = std.crypto.hash.sha2.Sha512;
const ChaChaPoly = std.crypto.aead.chacha_poly.ChaCha20Poly1305;
const secureZero = std.crypto.secureZero;

/// Length of the key both sides store.
pub const psk_length = Noise.psk_length;
/// Longest name a side may send.
pub const name_max_length = constants.name_max_bytes;

const sid_length = constants.pair_sid_length;
const secrets_length = psk_length + constants.peer_id_length;
/// Length of the PSK and the host's id, sealed.
pub const sealed_secrets_length = secrets_length + ChaChaPoly.tag_length;
/// Length of the device's id, sealed.
pub const sealed_ack_length = constants.peer_id_length + ChaChaPoly.tag_length;
/// Every field starts with its length as this, little endian.
pub const field_length = u16;

/// The device's answer to the host's kind byte.
pub const Status = enum(u8) { go_on = 0, not_open = 1, busy = 2, _ };

/// `NotOpen` and `Busy` are the device's status, `WrongCode` a confirmation tag that does not match,
/// `BadSeal` a sealed PSK or ack that does not open, `BadName` and `BadLength` a refused field.
pub const Error = error{
    NotOpen,
    Busy,
    BadStatus,
    WrongCode,
    BadSeal,
    BadName,
    BadLength,
} || Channel.Error || CPace.Error || Noise.Error || std.Io.Reader.Error || std.Io.Writer.Error;

/// The result of a pairing: the peer's name and id, and the key. The caller stores the key, then `deinit`.
pub const Paired = struct {
    psk: [psk_length]u8,
    id: peer_id.Id,
    name_buffer: [name_max_length]u8,
    name_length: u8,

    /// The peer's name, already checked with `validName`.
    pub fn name(paired: *const Paired) []const u8 {
        return paired.name_buffer[0..paired.name_length];
    }

    /// Zeroes the key.
    pub fn deinit(paired: *Paired) void {
        secureZero(u8, &paired.psk);
    }
};

/// What the device's caller says about its pairing window for this connection.
pub const Window = union(enum) {
    /// Open with this code.
    open: []const u8,
    /// No window open.
    closed,
    /// Another pairing runs right now.
    busy,
};

/// The device's side once the PSK opened: store `paired.psk`, then `confirm`, then `deinit`.
pub const Accepted = struct {
    paired: Paired,
    writer: *std.Io.Writer,
    cipher: Noise.CipherState,
    /// What the seals are bound to, the first `ad_length` bytes.
    ad: [ad_max_length]u8,
    ad_length: u8,

    /// Longest `ad`, the transcript of a pairing by request.
    pub const ad_max_length = Sha512.digest_length;

    /// Sends `own_id` sealed, the ack the host waits for before it stores the key. Call it only once the key is
    /// stored.
    pub fn confirm(accepted: *Accepted, own_id: peer_id.Id) Error!void {
        var sealed: [sealed_ack_length]u8 = undefined;
        _ = try accepted.cipher.encrypt(accepted.ad[0..accepted.ad_length], &own_id, &sealed);
        accepted.cipher.deinit();
        try writeField(accepted.writer, &sealed);
        try accepted.writer.flush();
    }

    /// Zeroes the key and the sealing key.
    pub fn deinit(accepted: *Accepted) void {
        accepted.paired.deinit();
        accepted.cipher.deinit();
    }
};

/// The host's side: version hello, kind, CPace with `code` as initiator, then sends a fresh PSK with
/// `own_id` and returns once the device acked it, so the caller stores the key only then.
pub fn dial(io: std.Io, reader: *std.Io.Reader, writer: *std.Io.Writer, code: []const u8, own_name: []const u8, own_id: peer_id.Id) Error!Paired {
    return dialFlipping(io, reader, writer, code, own_name, own_id, null);
}

/// The device's side, called once the listener ran `Channel.acceptHello` and read `constants.pair_kind`.
/// Sends the status for `window` and returns `NotOpen` or `Busy` if it is not open. Sets `used.*`
/// once `Yb` is being sent: from then on the window is used up whatever this returns, so close it.
pub fn accept(
    io: std.Io,
    reader: *std.Io.Reader,
    writer: *std.Io.Writer,
    window: Window,
    own_name: []const u8,
    used: *bool,
) Error!Accepted {
    used.* = false;
    const code = switch (window) {
        .open => |open_code| open_code,
        .closed => return refuse(writer, .not_open, error.NotOpen),
        .busy => return refuse(writer, .busy, error.Busy),
    };
    if (!validName(own_name)) return error.BadName;
    try writer.writeByte(@backingInt(Status.go_on));
    try writer.flush();

    const sid = try readFixed(reader, sid_length);
    const ya = try readFixed(reader, CPace.message_length);
    var paired: Paired = undefined;
    defer paired.deinit();
    paired.name_length = try readName(reader, &paired.name_buffer);

    var cp = try CPace.init(io, .responder, code, constants.pair_ci, &sid, own_name);
    defer cp.deinit();
    var session = try cp.finish(ya, paired.name());
    defer session.deinit();

    used.* = true;
    try writeField(writer, &cp.message());
    try writeField(writer, own_name);
    try writeField(writer, &session.tag);
    try writer.flush();

    session.verifyPeer(try readFixed(reader, CPace.tag_length)) catch return error.WrongCode;
    var cipher: Noise.CipherState = .{ .k = sealKey(&session.isk) };
    defer cipher.deinit();
    const sealed = try readFixed(reader, sealed_secrets_length);
    try openSecrets(&cipher, &sid, &sealed, &paired);
    var accepted: Accepted = .{ .paired = paired, .writer = writer, .cipher = cipher, .ad = undefined, .ad_length = sid_length };
    @memcpy(accepted.ad[0..sid_length], &sid);
    return accepted;
}

/// Seals `paired.psk` and `own_id` for the device, `cipher` must be fresh.
pub fn sealSecrets(cipher: *Noise.CipherState, ad: []const u8, paired: *const Paired, own_id: peer_id.Id) Error![sealed_secrets_length]u8 {
    var secrets = paired.psk ++ own_id;
    defer secureZero(u8, &secrets);
    var sealed: [sealed_secrets_length]u8 = undefined;
    _ = try cipher.encrypt(ad, &secrets, &sealed);
    return sealed;
}

/// Opens what `sealSecrets` made into `paired.psk` and `paired.id`.
pub fn openSecrets(cipher: *Noise.CipherState, ad: []const u8, sealed: *const [sealed_secrets_length]u8, paired: *Paired) Error!void {
    var secrets: [secrets_length]u8 = undefined;
    defer secureZero(u8, &secrets);
    _ = cipher.decrypt(ad, sealed, &secrets) catch |err| return sealError(err);
    paired.psk = secrets[0..psk_length].*;
    paired.id = secrets[psk_length..].*;
}

/// Opens the device's ack, `cipher` must have sealed the secrets.
pub fn openAck(cipher: *Noise.CipherState, ad: []const u8, ack: *const [sealed_ack_length]u8, id: *peer_id.Id) Error!void {
    _ = cipher.decrypt(ad, ack, id) catch |err| return sealError(err);
}

fn sealError(err: Noise.Error) Error {
    return switch (err) {
        error.AuthenticationFailed => error.BadSeal,
        else => err,
    };
}

/// Whether `text` is a name a side may send: 1 to 63 letters, digits, `.`, `_` or `-`, not `local`.
pub fn validName(text: []const u8) bool {
    if (text.len == 0 or text.len > name_max_length) return false;
    if (std.mem.eql(u8, text, constants.local_device_name)) return false;
    for (text) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '_' and c != '-') return false;
    }
    return true;
}

fn dialFlipping(
    io: std.Io,
    reader: *std.Io.Reader,
    writer: *std.Io.Writer,
    code: []const u8,
    own_name: []const u8,
    own_id: peer_id.Id,
    flip: ?usize,
) Error!Paired {
    if (!validName(own_name)) return error.BadName;
    const hello = try Channel.dialHello(reader, writer);
    try writer.writeByte(constants.pair_kind);
    try writer.flush();
    readStatus(reader) catch |e| return hello.explain(e);

    var sid: [sid_length]u8 = undefined;
    io.random(&sid);
    var cp = try CPace.init(io, .initiator, code, constants.pair_ci, &sid, own_name);
    defer cp.deinit();
    try writeField(writer, &sid);
    try writeField(writer, &cp.message());
    try writeField(writer, own_name);
    try writer.flush();

    const yb = try readFixed(reader, CPace.message_length);
    var paired: Paired = undefined;
    defer paired.deinit();
    paired.name_length = try readName(reader, &paired.name_buffer);
    const tb = try readFixed(reader, CPace.tag_length);
    var session = try cp.finish(yb, paired.name());
    defer session.deinit();
    session.verifyPeer(tb) catch return error.WrongCode;

    io.random(&paired.psk);
    var cipher: Noise.CipherState = .{ .k = sealKey(&session.isk) };
    defer cipher.deinit();
    var sealed = try sealSecrets(&cipher, &sid, &paired, own_id);
    if (flip) |i| sealed[i] ^= 1;
    try writeField(writer, &session.tag);
    try writeField(writer, &sealed);
    try writer.flush();

    const ack = try readFixed(reader, sealed_ack_length);
    try openAck(&cipher, &sid, &ack, &paired.id);
    return paired;
}

/// Reads the device's answer to the kind byte, an error unless it says go on.
pub fn readStatus(reader: *std.Io.Reader) Error!void {
    return switch (@as(Status, @fromBackingInt(@intCast(try reader.takeByte())))) {
        .go_on => {},
        .not_open => error.NotOpen,
        .busy => error.Busy,
        _ => error.BadStatus,
    };
}

/// Sends `status` instead of going on, returns `err`.
pub fn refuse(writer: *std.Io.Writer, status: Status, err: Error) Error {
    writer.writeByte(@backingInt(status)) catch |write_err| return write_err;
    writer.flush() catch |write_err| return write_err;
    return err;
}

fn sealKey(isk: *const [CPace.key_length]u8) [ChaChaPoly.key_length]u8 {
    var hash = Sha512.init(.{});
    defer secureZero(u8, std.mem.asBytes(&hash));
    var digest: [Sha512.digest_length]u8 = undefined;
    defer secureZero(u8, &digest);
    hash.update(constants.pair_psk_label);
    hash.update(isk);
    hash.final(&digest);
    return digest[0..ChaChaPoly.key_length].*;
}

/// Writes a field without flushing.
pub fn writeField(writer: *std.Io.Writer, bytes: []const u8) Error!void {
    try writer.writeInt(field_length, @intCast(bytes.len), .little);
    try writer.writeAll(bytes);
}

/// Reads a field of exactly `length` bytes.
pub fn readFixed(reader: *std.Io.Reader, comptime length: usize) Error![length]u8 {
    if (try reader.takeInt(field_length, .little) != length) return error.BadLength;
    var bytes: [length]u8 = undefined;
    try reader.readSliceAll(&bytes);
    return bytes;
}

/// Reads a name into `buffer` and returns its length, refused unless it is a `validName`.
pub fn readName(reader: *std.Io.Reader, buffer: *[name_max_length]u8) Error!u8 {
    const length = try reader.takeInt(field_length, .little);
    if (length == 0 or length > name_max_length) return error.BadName;
    try reader.readSliceAll(buffer[0..length]);
    if (!validName(buffer[0..length])) return error.BadName;
    return @intCast(length);
}

const test_code = "123456";
const test_host_id: peer_id.Id = @splat(1);
const test_device_id: peer_id.Id = @splat(2);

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
    }

    fn dialWith(link: *Link, code: []const u8, flip: ?usize) Error!Paired {
        return dialFlipping(link.io, &link.client_reader.interface, &link.client_writer.interface, code, "host", test_host_id, flip);
    }
};

const Device = struct {
    link: *Link,
    window: Window,
    used: bool = false,
    err: ?anyerror = null,
    paired: ?Paired = null,

    fn run(device: *Device) void {
        device.serve() catch |err| {
            device.err = err;
            device.link.closeServer();
        };
    }

    fn serve(device: *Device) !void {
        const reader = &device.link.server_reader.interface;
        const writer = &device.link.server_writer.interface;
        _ = try Channel.acceptHello(reader, writer);
        if (try reader.takeByte() != constants.pair_kind) return error.WrongKind;
        var accepted = try accept(device.link.io, reader, writer, device.window, "device", &device.used);
        defer accepted.deinit();
        device.paired = accepted.paired;
        try accepted.confirm(test_device_id);
    }
};

fn startDevice(link: *Link, device: *Device, window: Window) !std.Thread {
    device.* = .{ .link = link, .window = window };
    return std.Thread.spawn(.{}, Device.run, .{device});
}

test "a pairing gives both sides the same fresh key and each other's names and ids" {
    var link: Link = undefined;
    try link.start();
    defer link.deinit();
    var device: Device = undefined;
    const thread = try startDevice(&link, &device, .{ .open = test_code });
    var paired = try link.dialWith(test_code, null);
    defer paired.deinit();
    thread.join();

    try std.testing.expectEqual(null, device.err);
    try std.testing.expect(device.used);
    const device_paired = device.paired.?;
    try std.testing.expectEqualSlices(u8, &paired.psk, &device_paired.psk);
    try std.testing.expect(!std.mem.allEqual(u8, &paired.psk, 0));
    try std.testing.expectEqualStrings("device", paired.name());
    try std.testing.expectEqualStrings("host", device_paired.name());
    try std.testing.expectEqual(test_device_id, paired.id);
    try std.testing.expectEqual(test_host_id, device_paired.id);
}

test "a wrong code fails the host with wrong_code and uses up the device's window" {
    var link: Link = undefined;
    try link.start();
    defer link.deinit();
    var device: Device = undefined;
    const thread = try startDevice(&link, &device, .{ .open = test_code });
    try std.testing.expectError(error.WrongCode, link.dialWith("654321", null));
    link.closeClient();
    thread.join();

    try std.testing.expectEqual(error.EndOfStream, device.err.?);
    try std.testing.expect(device.used);
    try std.testing.expectEqual(null, device.paired);
}

test "a closed or busy window answers before any CPace" {
    const cases = [_]struct { Window, Error }{ .{ .closed, error.NotOpen }, .{ .busy, error.Busy } };
    for (cases) |case| {
        var link: Link = undefined;
        try link.start();
        defer link.deinit();
        var device: Device = undefined;
        const thread = try startDevice(&link, &device, case[0]);
        try std.testing.expectError(case[1], link.dialWith(test_code, null));
        thread.join();
        try std.testing.expectEqual(case[1], device.err.?);
        try std.testing.expect(!device.used);
    }
}

test "a tampered sealed key fails the device after its window is used and the host gets no key" {
    var link: Link = undefined;
    try link.start();
    defer link.deinit();
    var device: Device = undefined;
    const thread = try startDevice(&link, &device, .{ .open = test_code });
    try std.testing.expectError(error.EndOfStream, link.dialWith(test_code, 3));
    thread.join();

    try std.testing.expectEqual(error.BadSeal, device.err.?);
    try std.testing.expect(device.used);
    try std.testing.expectEqual(null, device.paired);
}

test "the device refuses a host name it may not store, before its window is used" {
    var cp = try CPace.init(std.testing.io, .initiator, test_code, constants.pair_ci, "", "x");
    defer cp.deinit();
    const ya = cp.message();
    const sid: [sid_length]u8 = @splat(1);
    for ([_][]const u8{ "local", "two words", "a/b" }) |bad| {
        var input: [256]u8 = undefined;
        var in: std.Io.Writer = .fixed(&input);
        try writeField(&in, &sid);
        try writeField(&in, &ya);
        try writeField(&in, bad);
        var reader: std.Io.Reader = .fixed(in.buffered());
        var output: [64]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&output);
        var used = true;
        try std.testing.expectError(error.BadName, accept(std.testing.io, &reader, &writer, .{ .open = test_code }, "device", &used));
        try std.testing.expect(!used);
        try std.testing.expectEqualSlices(u8, &.{@backingInt(Status.go_on)}, writer.buffered());
    }
}

test "the host refuses a device name it may not store" {
    const yb: [CPace.message_length]u8 = @splat(2);
    var input: [256]u8 = undefined;
    var in: std.Io.Writer = .fixed(&input);
    try in.writeAll(constants.wire_magic);
    try in.writeInt(u16, constants.protocol_version, .little);
    try in.writeByte(@backingInt(Status.go_on));
    try writeField(&in, &yb);
    try writeField(&in, "local");
    var reader: std.Io.Reader = .fixed(in.buffered());
    var output: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&output);
    try std.testing.expectError(error.BadName, dial(std.testing.io, &reader, &writer, test_code, "host", test_host_id));
}

test "an own name that may not be sent fails before anything is written" {
    var reader: std.Io.Reader = .fixed("");
    var output: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&output);
    try std.testing.expectError(error.BadName, dial(std.testing.io, &reader, &writer, test_code, "local", test_host_id));
    try std.testing.expectEqual(0, writer.buffered().len);
}

test "fields of the wrong length are refused" {
    var input: [256]u8 = undefined;
    var in: std.Io.Writer = .fixed(&input);
    try writeField(&in, "short");
    var reader: std.Io.Reader = .fixed(in.buffered());
    try std.testing.expectError(error.BadLength, readFixed(&reader, sid_length));
    const long: [name_max_length + 1]u8 = @splat('a');
    in = .fixed(&input);
    try writeField(&in, &long);
    var name_reader: std.Io.Reader = .fixed(in.buffered());
    var buffer: [name_max_length]u8 = undefined;
    try std.testing.expectError(error.BadName, readName(&name_reader, &buffer));
}

test "names keep to letters, digits, dot, underscore and dash" {
    try std.testing.expect(validName("my-pc.lan_1"));
    try std.testing.expect(!validName(""));
    try std.testing.expect(!validName("local"));
    try std.testing.expect(!validName("caf\xc3\xa9"));
    const longest: [name_max_length]u8 = @splat('a');
    try std.testing.expect(validName(&longest));
    try std.testing.expect(!validName(&longest ++ "a"));
}
