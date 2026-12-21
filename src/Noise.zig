//! The `Noise_NNpsk0_25519_ChaChaPoly_SHA256` handshake (Noise spec rev 34) as a state machine
//! without I/O: messages are written into and read from caller buffers. Pattern `psk, e` / `e, ee`.
//! After both messages, `split` gives the transport ciphers and the handshake hash.

const std = @import("std");

const X25519 = std.crypto.dh.X25519;
const ChaChaPoly = std.crypto.aead.chacha_poly.ChaCha20Poly1305;
const Sha256 = std.crypto.hash.sha2.Sha256;
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;
const secureZero = std.crypto.secureZero;

const Noise = @This();

/// The full Noise protocol name, hashed into the initial handshake hash.
pub const protocol_name = "Noise_NNpsk0_25519_ChaChaPoly_SHA256";
/// Length of the pre-shared key.
pub const psk_length = 32;
/// Length of the handshake hash and the chaining key.
pub const hash_length = Sha256.digest_length;
/// Bytes a ciphertext is longer than its plaintext once a key is set.
pub const tag_length = ChaChaPoly.tag_length;
/// Noise caps every message at this many bytes, enforced here for handshake messages.
pub const max_message_length = 65535;

const dh_length = X25519.public_length;
const key_length = ChaChaPoly.key_length;
const nonce_prefix_length = 4;
// The spec reserves this nonce, a cipher that reaches it refuses to go on instead of wrapping.
const nonce_reserved: u64 = std.math.maxInt(u64);

/// Everything the handshake and the ciphers can fail with.
pub const Error = error{
    BufferTooSmall,
    MessageTooShort,
    MessageTooLong,
    NonceExhausted,
    WrongTurn,
    HandshakeNotFinished,
} || std.crypto.errors.AuthenticationError || std.crypto.errors.IdentityElementError;

/// Which side of the handshake this is: the initiator writes the first message.
pub const Role = enum { initiator, responder };

const Step = enum { first_message, second_message, finished, split, failed };

role: Role,
step: Step,
symmetric: SymmetricState,
e: X25519.KeyPair,
re: [dh_length]u8,
psk: [psk_length]u8,

/// A ChaCha20-Poly1305 key with its 64-bit nonce counter. Without a key it passes data through.
pub const CipherState = struct {
    k: ?[key_length]u8 = null,
    n: u64 = 0,

    /// Encrypts `plaintext` with `ad` into `out` (must not overlap), returns the written length.
    pub fn encrypt(cs: *CipherState, ad: []const u8, plaintext: []const u8, out: []u8) Error!usize {
        const k = cs.k orelse return passThrough(plaintext, out);
        if (cs.n == nonce_reserved) return error.NonceExhausted;
        const len = plaintext.len + tag_length;
        if (out.len < len) return error.BufferTooSmall;
        ChaChaPoly.encrypt(out[0..plaintext.len], out[plaintext.len..][0..tag_length], plaintext, ad, nonce(cs.n), k);
        cs.n += 1;
        return len;
    }

    /// Decrypts `ciphertext` with `ad` into `out` (must not overlap), returns the plaintext length.
    /// A failed decryption leaves the nonce where it was.
    pub fn decrypt(cs: *CipherState, ad: []const u8, ciphertext: []const u8, out: []u8) Error!usize {
        const k = cs.k orelse return passThrough(ciphertext, out);
        if (cs.n == nonce_reserved) return error.NonceExhausted;
        if (ciphertext.len < tag_length) return error.MessageTooShort;
        const len = ciphertext.len - tag_length;
        if (out.len < len) return error.BufferTooSmall;
        try ChaChaPoly.decrypt(out[0..len], ciphertext[0..len], ciphertext[len..][0..tag_length].*, ad, nonce(cs.n), k);
        cs.n += 1;
        return len;
    }

    /// Zeroes the key.
    pub fn deinit(cs: *CipherState) void {
        if (cs.k) |*k| secureZero(u8, k);
        cs.k = null;
        cs.n = 0;
    }

    fn nonce(n: u64) [ChaChaPoly.nonce_length]u8 {
        var bytes: [ChaChaPoly.nonce_length]u8 = @splat(0);
        std.mem.writeInt(u64, bytes[nonce_prefix_length..], n, .little);
        return bytes;
    }

    fn passThrough(data: []const u8, out: []u8) Error!usize {
        if (out.len < data.len) return error.BufferTooSmall;
        @memcpy(out[0..data.len], data);
        return data.len;
    }
};

/// The send and receive ciphers of one side after the handshake, and the handshake hash.
pub const Transport = struct {
    send: CipherState,
    receive: CipherState,
    handshake_hash: [hash_length]u8,

    /// Zeroes both keys.
    pub fn deinit(t: *Transport) void {
        t.send.deinit();
        t.receive.deinit();
    }
};

const SymmetricState = struct {
    ck: [hash_length]u8,
    h: [hash_length]u8,
    cipher: CipherState = .{},

    fn init(name: []const u8) SymmetricState {
        var h: [hash_length]u8 = @splat(0);
        if (name.len <= hash_length) @memcpy(h[0..name.len], name) else Sha256.hash(name, &h, .{});
        return .{ .ck = h, .h = h };
    }

    fn mixHash(ss: *SymmetricState, data: []const u8) void {
        var hasher = Sha256.init(.{});
        hasher.update(&ss.h);
        hasher.update(data);
        hasher.final(&ss.h);
    }

    fn mixKey(ss: *SymmetricState, ikm: []const u8) void {
        var out = hkdf(2, &ss.ck, ikm);
        defer secureZero(u8, std.mem.asBytes(&out));
        ss.ck = out[0];
        ss.cipher = .{ .k = out[1] };
    }

    fn mixKeyAndHash(ss: *SymmetricState, ikm: []const u8) void {
        var out = hkdf(3, &ss.ck, ikm);
        defer secureZero(u8, std.mem.asBytes(&out));
        ss.ck = out[0];
        ss.mixHash(&out[1]);
        ss.cipher = .{ .k = out[2] };
    }

    fn encryptAndHash(ss: *SymmetricState, plaintext: []const u8, out: []u8) Error!usize {
        const len = try ss.cipher.encrypt(&ss.h, plaintext, out);
        ss.mixHash(out[0..len]);
        return len;
    }

    fn decryptAndHash(ss: *SymmetricState, ciphertext: []const u8, out: []u8) Error!usize {
        const len = try ss.cipher.decrypt(&ss.h, ciphertext, out);
        ss.mixHash(ciphertext);
        return len;
    }

    fn deinit(ss: *SymmetricState) void {
        secureZero(u8, &ss.ck);
        secureZero(u8, &ss.h);
        ss.cipher.deinit();
    }
};

// HKDF as Noise section 4.3 defines it, with HMAC-SHA256 and 2 or 3 outputs.
fn hkdf(comptime outputs: usize, ck: *const [hash_length]u8, ikm: []const u8) [outputs][hash_length]u8 {
    var temp_key: [HmacSha256.mac_length]u8 = undefined;
    defer secureZero(u8, &temp_key);
    HmacSha256.create(&temp_key, ikm, ck);
    var out: [outputs][hash_length]u8 = undefined;
    for (0..outputs) |i| {
        var mac = HmacSha256.init(&temp_key);
        const counter: u8 = @intCast(i + 1);
        if (i > 0) mac.update(&out[i - 1]);
        mac.update(&.{counter});
        mac.final(&out[i]);
    }
    return out;
}

/// Starts a handshake with a fresh ephemeral key from `io`'s secure randomness.
pub fn init(io: std.Io, role: Role, prologue: []const u8, psk: [psk_length]u8) Noise {
    return initWithEphemeral(role, prologue, psk, X25519.KeyPair.generate(io));
}

/// Starts a handshake with the given ephemeral key pair, for test vectors.
pub fn initWithEphemeral(role: Role, prologue: []const u8, psk: [psk_length]u8, e: X25519.KeyPair) Noise {
    var symmetric: SymmetricState = .init(protocol_name);
    symmetric.mixHash(prologue);
    return .{ .role = role, .step = .first_message, .symmetric = symmetric, .e = e, .re = undefined, .psk = psk };
}

/// Writes this side's next handshake message carrying `payload` into `out`, returns its length.
/// Any error except `BufferTooSmall`, `MessageTooLong` and `WrongTurn` ends the handshake.
pub fn writeMessage(hs: *Noise, payload: []const u8, out: []u8) Error!usize {
    if (hs.step != hs.writeStep()) return error.WrongTurn;
    const len = dh_length + payload.len + tag_length;
    if (len > max_message_length) return error.MessageTooLong;
    if (out.len < len) return error.BufferTooSmall;
    errdefer hs.step = .failed;
    if (hs.step == .first_message) hs.symmetric.mixKeyAndHash(&hs.psk);
    out[0..dh_length].* = hs.e.public_key;
    hs.mixEphemeral(&hs.e.public_key);
    if (hs.step == .second_message) try hs.mixEphemeralDh();
    const written = dh_length + try hs.symmetric.encryptAndHash(payload, out[dh_length..]);
    hs.advance();
    return written;
}

/// Reads the peer's next handshake message, writes its payload into `payload_out`, returns the payload length.
/// Any error except `BufferTooSmall`, `MessageTooShort`, `MessageTooLong` and `WrongTurn` ends the handshake.
pub fn readMessage(hs: *Noise, message: []const u8, payload_out: []u8) Error!usize {
    if (hs.step != hs.readStep()) return error.WrongTurn;
    if (message.len > max_message_length) return error.MessageTooLong;
    if (message.len < dh_length + tag_length) return error.MessageTooShort;
    if (payload_out.len < message.len - dh_length - tag_length) return error.BufferTooSmall;
    errdefer hs.step = .failed;
    if (hs.step == .first_message) hs.symmetric.mixKeyAndHash(&hs.psk);
    hs.re = message[0..dh_length].*;
    hs.mixEphemeral(&hs.re);
    if (hs.step == .second_message) try hs.mixEphemeralDh();
    const len = try hs.symmetric.decryptAndHash(message[dh_length..], payload_out);
    hs.advance();
    return len;
}

/// After both messages: this side's transport ciphers and the handshake hash. Zeroes the handshake state.
pub fn split(hs: *Noise) Error!Transport {
    if (hs.step != .finished) return error.HandshakeNotFinished;
    var keys = hkdf(2, &hs.symmetric.ck, "");
    defer secureZero(u8, std.mem.asBytes(&keys));
    const initiator_to_responder: CipherState = .{ .k = keys[0] };
    const responder_to_initiator: CipherState = .{ .k = keys[1] };
    const transport: Transport = switch (hs.role) {
        .initiator => .{ .send = initiator_to_responder, .receive = responder_to_initiator, .handshake_hash = hs.symmetric.h },
        .responder => .{ .send = responder_to_initiator, .receive = initiator_to_responder, .handshake_hash = hs.symmetric.h },
    };
    hs.deinit();
    hs.step = .split;
    return transport;
}

/// Zeroes the keys, the psk and the ephemeral secret.
pub fn deinit(hs: *Noise) void {
    hs.symmetric.deinit();
    secureZero(u8, &hs.e.secret_key);
    secureZero(u8, &hs.psk);
}

fn writeStep(hs: *const Noise) Step {
    return if (hs.role == .initiator) .first_message else .second_message;
}

fn readStep(hs: *const Noise) Step {
    return if (hs.role == .initiator) .second_message else .first_message;
}

fn advance(hs: *Noise) void {
    hs.step = if (hs.step == .first_message) .second_message else .finished;
}

// In psk handshakes the `e` token also feeds the public key into the chaining key (spec section 9.2).
fn mixEphemeral(hs: *Noise, public_key: *const [dh_length]u8) void {
    hs.symmetric.mixHash(public_key);
    hs.symmetric.mixKey(public_key);
}

fn mixEphemeralDh(hs: *Noise) Error!void {
    var shared = try X25519.scalarmult(hs.e.secret_key, hs.re);
    defer secureZero(u8, &shared);
    hs.symmetric.mixKey(&shared);
}

const Vector = struct {
    protocol_name: []const u8,
    init_prologue: []const u8,
    init_psks: []const []const u8,
    init_ephemeral: []const u8,
    resp_prologue: []const u8,
    resp_psks: []const []const u8,
    resp_ephemeral: []const u8,
    handshake_hash: []const u8,
    messages: []const struct { payload: []const u8, ciphertext: []const u8 },
};

const vector_json = @embedFile("testdata/noise_NNpsk0_25519_ChaChaPoly_SHA256.json");
const test_buffer_length = 256;

fn fromHex(out: []u8, hex: []const u8) ![]u8 {
    return std.fmt.hexToBytes(out, hex);
}

fn fromHexArray(comptime n: usize, hex: []const u8) ![n]u8 {
    var out: [n]u8 = undefined;
    if ((try fromHex(&out, hex)).len != n) return error.TestUnexpectedResult;
    return out;
}

fn testPair(psk_initiator: [psk_length]u8, psk_responder: [psk_length]u8) [2]Noise {
    const prologue = "tachytome test";
    const initiator_seed: [X25519.seed_length]u8 = @splat(1);
    const responder_seed: [X25519.seed_length]u8 = @splat(2);
    return .{
        initWithEphemeral(.initiator, prologue, psk_initiator, .generateDeterministic(initiator_seed)),
        initWithEphemeral(.responder, prologue, psk_responder, .generateDeterministic(responder_seed)),
    };
}

test "both roles match the published NNpsk0 test vector, handshake and transport" {
    const parsed = try std.json.parseFromSlice(Vector, std.testing.allocator, vector_json, .{});
    defer parsed.deinit();
    const v = parsed.value;
    try std.testing.expectEqualStrings(protocol_name, v.protocol_name);

    var prologue_buf: [test_buffer_length]u8 = undefined;
    const init_prologue = try fromHex(&prologue_buf, v.init_prologue);
    var initiator = initWithEphemeral(.initiator, init_prologue, try fromHexArray(psk_length, v.init_psks[0]), .generateDeterministic(try fromHexArray(X25519.seed_length, v.init_ephemeral)));
    const resp_prologue = try fromHex(&prologue_buf, v.resp_prologue);
    var responder = initWithEphemeral(.responder, resp_prologue, try fromHexArray(psk_length, v.resp_psks[0]), .generateDeterministic(try fromHexArray(X25519.seed_length, v.resp_ephemeral)));

    var payload_buf: [test_buffer_length]u8 = undefined;
    var expected_buf: [test_buffer_length]u8 = undefined;
    var wire: [test_buffer_length]u8 = undefined;
    var read: [test_buffer_length]u8 = undefined;

    for (v.messages[0..2], 0..) |m, i| {
        const sender = if (i == 0) &initiator else &responder;
        const receiver = if (i == 0) &responder else &initiator;
        const payload = try fromHex(&payload_buf, m.payload);
        const expected = try fromHex(&expected_buf, m.ciphertext);
        const len = try sender.writeMessage(payload, &wire);
        try std.testing.expectEqualSlices(u8, expected, wire[0..len]);
        const read_len = try receiver.readMessage(wire[0..len], &read);
        try std.testing.expectEqualSlices(u8, payload, read[0..read_len]);
    }

    var initiator_transport = try initiator.split();
    defer initiator_transport.deinit();
    var responder_transport = try responder.split();
    defer responder_transport.deinit();
    const handshake_hash = try fromHexArray(hash_length, v.handshake_hash);
    try std.testing.expectEqual(handshake_hash, initiator_transport.handshake_hash);
    try std.testing.expectEqual(handshake_hash, responder_transport.handshake_hash);

    for (v.messages[2..], 0..) |m, i| {
        const sender = if (i % 2 == 0) &initiator_transport.send else &responder_transport.send;
        const receiver = if (i % 2 == 0) &responder_transport.receive else &initiator_transport.receive;
        const payload = try fromHex(&payload_buf, m.payload);
        const expected = try fromHex(&expected_buf, m.ciphertext);
        const len = try sender.encrypt("", payload, &wire);
        try std.testing.expectEqualSlices(u8, expected, wire[0..len]);
        const read_len = try receiver.decrypt("", wire[0..len], &read);
        try std.testing.expectEqualSlices(u8, payload, read[0..read_len]);
    }
}

test "a wrong psk fails the first message and ends the handshake" {
    var pair = testPair(@splat(7), @splat(8));
    var wire: [test_buffer_length]u8 = undefined;
    var read: [test_buffer_length]u8 = undefined;
    const len = try pair[0].writeMessage("hello", &wire);
    try std.testing.expectError(error.AuthenticationFailed, pair[1].readMessage(wire[0..len], &read));
    try std.testing.expectError(error.WrongTurn, pair[1].writeMessage("", &wire));
    try std.testing.expectError(error.HandshakeNotFinished, pair[1].split());
}

test "a handshake message with any byte changed fails" {
    var wire: [test_buffer_length]u8 = undefined;
    var read: [test_buffer_length]u8 = undefined;
    const first_len = blk: {
        var probe = testPair(@splat(7), @splat(7));
        break :blk try probe[0].writeMessage("hello", &wire);
    };
    for (0..first_len) |i| {
        var tampered = testPair(@splat(7), @splat(7));
        _ = try tampered[0].writeMessage("hello", &wire);
        wire[i] ^= 1;
        try std.testing.expectError(error.AuthenticationFailed, tampered[1].readMessage(wire[0..first_len], &read));
    }
    var pair = testPair(@splat(7), @splat(7));
    const len = try pair[0].writeMessage("hello", &wire);
    _ = try pair[1].readMessage(wire[0..len], &read);
    const second_len = try pair[1].writeMessage("world", &wire);
    wire[second_len - 1] ^= 1;
    try std.testing.expectError(error.AuthenticationFailed, pair[0].readMessage(wire[0..second_len], &read));
}

test "a cipher at the last nonce encrypts once more, then refuses" {
    var cs: CipherState = .{ .k = @splat(3), .n = nonce_reserved - 1 };
    var wire: [test_buffer_length]u8 = undefined;
    var read: [test_buffer_length]u8 = undefined;
    const len = try cs.encrypt("", "last", &wire);
    try std.testing.expectEqual(nonce_reserved, cs.n);
    try std.testing.expectError(error.NonceExhausted, cs.encrypt("", "again", &wire));
    try std.testing.expectError(error.NonceExhausted, cs.decrypt("", wire[0..len], &read));
    try std.testing.expectEqual(nonce_reserved, cs.n);
}
