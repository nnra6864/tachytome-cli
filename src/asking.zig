//! The exchange of "Pairing by request" in doc/DESIGN.md over any reader and writer pair: first both sides agree on a
//! number, then each waits for its user and for the peer. Every error means the connection must be closed, timeouts are the caller's.

const std = @import("std");
const Ask = @import("Ask.zig");
const constants = @import("constants.zig");
const Channel = @import("Channel.zig");
const log = @import("log.zig");
const Noise = @import("Noise.zig");
const pairing = @import("pairing.zig");
const pairing_file = @import("pairing_file.zig");
const peer_id = @import("peer_id.zig");

const Io = std.Io;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Sha512 = std.crypto.hash.sha2.Sha512;
const X25519 = std.crypto.dh.X25519;
const secureZero = std.crypto.secureZero;

const nonce_length = 32;
const Nonce = [nonce_length]u8;
const Transcript = [Sha512.digest_length]u8;

/// `Declined` is a no from either user, `BadCommit` a device that answered with another nonce than it promised,
/// `BadOrder` a message before its turn.
pub const Error = error{ Declined, BadCommit, BadOrder, IdentityElement } || pairing.Error || Io.ConcurrentError || Io.Cancelable;

/// What both sides know once they have the number. The caller calls `deinit`.
pub const Agreed = struct {
    number: Ask.Number,
    transcript: Transcript,
    cipher: Noise.CipherState,
    name_buffer: [pairing.name_max_length]u8,
    name_length: u8,

    /// The peer's name, already checked with `pairing.validName`.
    pub fn name(agreed: *const Agreed) []const u8 {
        return agreed.name_buffer[0..agreed.name_length];
    }

    /// Zeroes the key.
    pub fn deinit(agreed: *Agreed) void {
        agreed.cipher.deinit();
    }
};

/// Both public keys, names and versions, the host's first.
const Sides = struct {
    ea: [X25519.public_length]u8,
    eb: [X25519.public_length]u8,
    host: []const u8,
    device: []const u8,
    hello: Channel.Hello,
};

/// The host's side up to the number: version hello, kind and the keys.
pub fn dial(io: Io, reader: *Io.Reader, writer: *Io.Writer, own_name: []const u8, agreed: *Agreed) Error!void {
    if (!pairing.validName(own_name)) return error.BadName;
    const hello = try Channel.dialHello(reader, writer);
    try writer.writeByte(constants.ask_kind);
    try writer.flush();
    pairing.readStatus(reader) catch |e| return hello.explain(e);

    var pair = X25519.KeyPair.generate(io);
    defer secureZero(u8, &pair.secret_key);
    try pairing.writeField(writer, &pair.public_key);
    try pairing.writeField(writer, own_name);
    try writer.flush();

    const eb = try pairing.readFixed(reader, X25519.public_length);
    agreed.name_length = try pairing.readName(reader, &agreed.name_buffer);
    const promised = try pairing.readFixed(reader, Sha256.digest_length);
    var na: Nonce = undefined;
    io.random(&na);
    try pairing.writeField(writer, &na);
    try writer.flush();

    const nb = try pairing.readFixed(reader, nonce_length);
    const sides: Sides = .{ .ea = pair.public_key, .eb = eb, .host = own_name, .device = agreed.name(), .hello = hello };
    if (!std.mem.eql(u8, &promised, &commit(&sides, &nb))) return error.BadCommit;
    try settle(agreed, &sides, &na, &nb, pair.secret_key, eb);
}

/// The device's side up to the number, called once the listener ran `Channel.acceptHello`, which gave
/// `hello`, and read `constants.ask_kind`. Sends the status, not `free` is `Busy`.
pub fn accept(io: Io, reader: *Io.Reader, writer: *Io.Writer, hello: Channel.Hello, free: bool, own_name: []const u8, agreed: *Agreed) Error!void {
    if (!free) return pairing.refuse(writer, .busy, error.Busy);
    if (!pairing.validName(own_name)) return error.BadName;
    try writer.writeByte(@backingInt(pairing.Status.go_on));
    try writer.flush();

    const ea = try pairing.readFixed(reader, X25519.public_length);
    agreed.name_length = try pairing.readName(reader, &agreed.name_buffer);
    var pair = X25519.KeyPair.generate(io);
    defer secureZero(u8, &pair.secret_key);
    var nb: Nonce = undefined;
    io.random(&nb);
    const sides: Sides = .{ .ea = ea, .eb = pair.public_key, .host = agreed.name(), .device = own_name, .hello = hello };
    try pairing.writeField(writer, &pair.public_key);
    try pairing.writeField(writer, own_name);
    try pairing.writeField(writer, &commit(&sides, &nb));
    try writer.flush();

    const na = try pairing.readFixed(reader, nonce_length);
    try pairing.writeField(writer, &nb);
    try writer.flush();
    try settle(agreed, &sides, &na, &nb, pair.secret_key, ea);
}

const Turn = union(enum) {
    user: Io.Cancelable!Ask.Answer,
    peer: Error!void,
};

/// The host's side after the number: a yes sends a fresh PSK with `own_id`, then the device's ack fills `paired`,
/// so the caller stores the key only then.
pub fn finishHost(agreed: *Agreed, io: Io, reader: *Io.Reader, writer: *Io.Writer, ask: *Ask, own_id: peer_id.Id, paired: *?pairing.Paired) Error!void {
    var fresh: pairing.Paired = .{ .psk = undefined, .id = undefined, .name_buffer = agreed.name_buffer, .name_length = agreed.name_length };
    defer fresh.deinit();
    io.random(&fresh.psk);

    var buffer: [2]Turn = undefined;
    var select: Io.Select(Turn) = .init(io, &buffer);
    defer select.cancelDiscard();
    var ack: [pairing.sealed_ack_length]u8 = undefined;
    var sent = false;
    try select.concurrent(.user, Ask.wait, .{ ask, io, .none });
    try select.concurrent(.peer, readAnswer, .{ reader, &ack });
    while (true) switch (try select.await()) {
        .user => |answer| {
            if (try answer == .no) return decline(writer);
            const sealed = try pairing.sealSecrets(&agreed.cipher, &agreed.transcript, &fresh, own_id);
            try pairing.writeField(writer, &sealed);
            try writer.flush();
            sent = true;
            try select.concurrent(.user, Ask.wait, .{ ask, io, .yes });
        },
        .peer => |result| {
            try result;
            if (!sent) return error.BadOrder;
            try pairing.openAck(&agreed.cipher, &agreed.transcript, &ack, &fresh.id);
            paired.* = fresh;
            return;
        },
    };
}

/// The device's side after the number: fills `accepted` once its user said yes and the PSK is there. The caller
/// stores the key and confirms it.
pub fn finishDevice(agreed: *Agreed, io: Io, reader: *Io.Reader, writer: *Io.Writer, ask: *Ask, accepted: *?pairing.Accepted) Error!void {
    var buffer: [2]Turn = undefined;
    var select: Io.Select(Turn) = .init(io, &buffer);
    defer select.cancelDiscard();
    var sealed: [pairing.sealed_secrets_length]u8 = undefined;
    var said_yes = false;
    var received = false;
    try select.concurrent(.user, Ask.wait, .{ ask, io, .none });
    try select.concurrent(.peer, readAnswer, .{ reader, &sealed });
    while (!said_yes or !received) switch (try select.await()) {
        .user => |answer| {
            if (try answer == .no) return decline(writer);
            said_yes = true;
            try select.concurrent(.user, Ask.wait, .{ ask, io, .yes });
        },
        .peer => |result| {
            try result;
            if (received) return error.BadOrder;
            received = true;
            // The host sends nothing more unless its user takes the yes back, this also sees it go away.
            try select.concurrent(.peer, readAnswer, .{ reader, &.{} });
        },
    };
    var paired: pairing.Paired = .{ .psk = undefined, .id = undefined, .name_buffer = agreed.name_buffer, .name_length = agreed.name_length };
    defer paired.deinit();
    try pairing.openSecrets(&agreed.cipher, &agreed.transcript, &sealed, &paired);
    accepted.* = .{ .paired = paired, .writer = writer, .cipher = agreed.cipher, .ad = agreed.transcript, .ad_length = agreed.transcript.len };
}

/// Why a request that was shown ended, for `last`.
pub fn errorKind(err: anyerror, ask: *Ask, io: Io) pairing_file.Error {
    return switch (err) {
        error.Declined => .declined,
        error.Timeout => .expired,
        error.EndOfStream, error.ReadFailed, error.WriteFailed => if (ask.isOver(io, Io.Clock.awake.now(io).toMilliseconds())) .expired else .lost,
        else => .failed,
    };
}

/// An empty field tells the peer no.
fn decline(writer: *Io.Writer) Error {
    sendNo(writer) catch |e| log.info("could not tell the other side no: {t}", .{e});
    return error.Declined;
}

fn sendNo(writer: *Io.Writer) Error!void {
    try pairing.writeField(writer, "");
    try writer.flush();
}

/// Reads the peer's next field, exactly `out.len` long, or a no.
fn readAnswer(reader: *Io.Reader, out: []u8) Error!void {
    const length = try reader.takeInt(pairing.field_length, .little);
    if (length == 0) return error.Declined;
    if (length != out.len) return error.BadLength;
    try reader.readSliceAll(out);
}

fn settle(agreed: *Agreed, sides: *const Sides, na: *const Nonce, nb: *const Nonce, secret: [X25519.secret_length]u8, peer: [X25519.public_length]u8) Error!void {
    var shared = try X25519.scalarmult(secret, peer);
    defer secureZero(u8, &shared);
    agreed.transcript = transcriptOf(sides, na, nb);
    agreed.number = numberOf(&agreed.transcript);
    agreed.cipher = .{ .k = keyOf(&shared, &agreed.transcript) };
}

fn addField(hash: anytype, bytes: []const u8) void {
    var length: [@sizeOf(pairing.field_length)]u8 = undefined;
    std.mem.writeInt(pairing.field_length, &length, @intCast(bytes.len), .little);
    hash.update(&length);
    hash.update(bytes);
}

fn addSides(hash: anytype, sides: *const Sides) void {
    addField(hash, &sides.ea);
    addField(hash, &sides.eb);
    addField(hash, sides.host);
    addField(hash, sides.device);
}

/// `C`, what binds the device to `nb` before it sees the host's nonce.
fn commit(sides: *const Sides, nb: *const Nonce) [Sha256.digest_length]u8 {
    var hash = Sha256.init(.{});
    hash.update(constants.ask_commit_label);
    addField(&hash, nb);
    addSides(&hash, sides);
    var digest: [Sha256.digest_length]u8 = undefined;
    hash.final(&digest);
    return digest;
}

/// `T`.
fn transcriptOf(sides: *const Sides, na: *const Nonce, nb: *const Nonce) Transcript {
    var hash = Sha512.init(.{});
    hash.update(constants.ask_transcript_label);
    hash.update(&sides.hello.bytes());
    addSides(&hash, sides);
    addField(&hash, na);
    addField(&hash, nb);
    var transcript: Transcript = undefined;
    hash.final(&transcript);
    return transcript;
}

fn numberOf(transcript: *const Transcript) Ask.Number {
    var hash = Sha512.init(.{});
    hash.update(constants.ask_number_label);
    hash.update(transcript);
    var digest: [Sha512.digest_length]u8 = undefined;
    hash.final(&digest);
    const count = comptime std.math.pow(u64, 10, constants.ask_number_digits);
    var value = std.mem.readInt(u64, digest[0..8], .little) % count;
    var number: Ask.Number = undefined;
    var i: usize = number.len;
    while (i > 0) {
        i -= 1;
        number[i] = '0' + @as(u8, @intCast(value % 10));
        value /= 10;
    }
    return number;
}

fn keyOf(shared: *const [X25519.shared_length]u8, transcript: *const Transcript) [Noise.psk_length]u8 {
    var hash = Sha512.init(.{});
    defer secureZero(u8, std.mem.asBytes(&hash));
    hash.update(constants.ask_key_label);
    hash.update(shared);
    hash.update(transcript);
    var digest: [Sha512.digest_length]u8 = undefined;
    defer secureZero(u8, &digest);
    hash.final(&digest);
    return digest[0..Noise.psk_length].*;
}

test "the commitment, the transcript, the number and the key match an independent implementation" {
    const sides: Sides = .{ .ea = @splat(1), .eb = @splat(2), .host = "desktop", .device = "laptop", .hello = .{ .dialer = 1, .listener = 1 } };
    const na: Nonce = @splat(3);
    const nb: Nonce = @splat(4);
    try std.testing.expectEqualStrings("2c802cc3ee4b484d062c085c3e3960bd8fe317e67e9a4c91d83814b7a1d8abe3", &std.fmt.bytesToHex(commit(&sides, &nb), .lower));
    const transcript = transcriptOf(&sides, &na, &nb);
    try std.testing.expectEqualStrings("d9e608f42960348a1000167a8dc5a21eecbba7726f4657a4e2511a60eedd2481eb96eba780e26af0e75a9a2f8f49fe5d37b0ab437313f0a17e5292feb812d64b", &std.fmt.bytesToHex(transcript, .lower));
    try std.testing.expectEqualStrings("182531", &numberOf(&transcript));
    try std.testing.expectEqualStrings("6368a40c6283f3a1cfeac07860b279030fd223c50d7651622db0f2ba2099e5de", &std.fmt.bytesToHex(keyOf(&@splat(5), &transcript), .lower));
}

/// What a device that is up to the number sends, for `dial`.
fn deviceScript(buffer: []u8, eb: [32]u8, promised: [32]u8, nb: Nonce) ![]const u8 {
    var out: Io.Writer = .fixed(buffer);
    try out.writeAll(&Channel.helloBytes(constants.protocol_version));
    try out.writeByte(@backingInt(pairing.Status.go_on));
    try pairing.writeField(&out, &eb);
    try pairing.writeField(&out, "device");
    try pairing.writeField(&out, &promised);
    try pairing.writeField(&out, &nb);
    return out.buffered();
}

test "the host refuses a device whose nonce isn't the one it promised" {
    var script: [512]u8 = undefined;
    const pair = X25519.KeyPair.generate(std.testing.io);
    var reader: Io.Reader = .fixed(try deviceScript(&script, pair.public_key, @splat(9), @splat(4)));
    var output: [512]u8 = undefined;
    var writer: Io.Writer = .fixed(&output);
    var agreed: Agreed = undefined;
    try std.testing.expectError(error.BadCommit, dial(std.testing.io, &reader, &writer, "host", &agreed));
}

test "a public key that gives an all zero secret is refused" {
    var input: [512]u8 = undefined;
    var in: Io.Writer = .fixed(&input);
    try pairing.writeField(&in, &@as([32]u8, @splat(0)));
    try pairing.writeField(&in, "host");
    try pairing.writeField(&in, &@as(Nonce, @splat(3)));
    var reader: Io.Reader = .fixed(in.buffered());
    var output: [512]u8 = undefined;
    var writer: Io.Writer = .fixed(&output);
    var agreed: Agreed = undefined;
    try std.testing.expectError(error.IdentityElement, accept(std.testing.io, &reader, &writer, .{ .dialer = 1, .listener = 1 }, true, "device", &agreed));
}

test "a taken request answers busy before anything else" {
    var reader: Io.Reader = .fixed("");
    var output: [8]u8 = undefined;
    var writer: Io.Writer = .fixed(&output);
    var agreed: Agreed = undefined;
    try std.testing.expectError(error.Busy, accept(std.testing.io, &reader, &writer, .{ .dialer = 1, .listener = 1 }, false, "device", &agreed));
    try std.testing.expectEqualSlices(u8, &.{@backingInt(pairing.Status.busy)}, writer.buffered());
}
