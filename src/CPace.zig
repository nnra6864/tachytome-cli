//! CPace-RISTRETTO255-SHA512 (draft-irtf-cfrg-cpace-21) in initiator-responder mode as a state
//! machine without I/O, plus the explicit key confirmation of the draft's section 10.4.
//! Each side sends `message()` with its AD, then `finish` with the peer's gives the `Session`.

const std = @import("std");

const Ristretto255 = std.crypto.ecc.Ristretto255;
const Sha512 = std.crypto.hash.sha2.Sha512;
const HmacSha512 = std.crypto.auth.hmac.sha2.HmacSha512;
const secureZero = std.crypto.secureZero;
const timingSafeEql = std.crypto.timing_safe.eql;

const CPace = @This();

/// The domain separation identifier of the Ristretto255 group, hashed into the generator.
pub const dsi = "CPaceRistretto255";
/// Length of the public share each side sends.
pub const message_length = Ristretto255.encoded_length;
/// Length of the ISK and the optional session id output.
pub const key_length = Sha512.digest_length;
/// Length of a key confirmation tag.
pub const tag_length = HmacSha512.mac_length;

const dsi_isk = dsi ++ "_ISK";
const mac_label = "CPaceMac";
const sid_output_label = "CPaceSidOutput";
const scalar_length = 32;
// sample_scalar clears the bits above group_size_bits, 252, which are the top four.
const scalar_top_mask: u8 = 0x0f;
const identity_encoding: [message_length]u8 = @splat(0);
const max_leb128_length = (@bitSizeOf(usize) + 6) / 7;

/// Everything the exchange can fail with. `InvalidEncoding` and `IdentityElement` mean the peer's
/// share is refused, `AuthenticationFailed` that the peer's tag does not match.
pub const Error = error{ AlreadyFinished, InvalidEncoding } ||
    std.crypto.errors.IdentityElementError || std.crypto.errors.AuthenticationError;

/// Which side this is: the initiator is party A of the draft, its share comes first in transcripts.
pub const Role = enum { initiator, responder };

role: Role,
y: [scalar_length]u8,
public_share: [message_length]u8,
sid: []const u8,
ad: []const u8,
finished: bool,

/// What both sides share after `finish`. Use `isk` only once `verifyPeer` accepted the peer's tag.
pub const Session = struct {
    /// The intermediate session key, equal on both sides only if PRS, CI, sid and both messages match.
    isk: [key_length]u8,
    /// The draft's public session id output, unique per run, for when no sid was given.
    sid_output: [key_length]u8,
    /// This side's confirmation tag, to send to the peer.
    tag: [tag_length]u8,
    /// The tag the peer must send, checked by `verifyPeer`.
    peer_tag: [tag_length]u8,

    /// Checks the peer's confirmation tag in constant time.
    pub fn verifyPeer(session: *const Session, tag: [tag_length]u8) Error!void {
        if (!timingSafeEql([tag_length]u8, tag, session.peer_tag)) return error.AuthenticationFailed;
    }

    /// Zeroes the keys.
    pub fn deinit(session: *Session) void {
        secureZero(u8, std.mem.asBytes(session));
    }
};

/// Starts an exchange with a fresh scalar from `io`'s randomness. `prs`, `ci` and `sid` must match
/// on both sides, `sid` and `ad` may be empty and must stay alive until `finish`.
pub fn init(io: std.Io, role: Role, prs: []const u8, ci: []const u8, sid: []const u8, ad: []const u8) Error!CPace {
    var y = sampleScalar(io);
    defer secureZero(u8, &y);
    return initWithScalar(role, prs, ci, sid, ad, y);
}

/// Starts an exchange with the given little endian scalar, for test vectors.
pub fn initWithScalar(role: Role, prs: []const u8, ci: []const u8, sid: []const u8, ad: []const u8, y: [scalar_length]u8) Error!CPace {
    const g = generator(prs, ci, sid);
    const share = g.mul(y) catch return error.IdentityElement;
    return .{ .role = role, .y = y, .public_share = share.toBytes(), .sid = sid, .ad = ad, .finished = false };
}

/// This side's public share Y, sent to the peer together with this side's AD.
pub fn message(cp: *const CPace) [message_length]u8 {
    return cp.public_share;
}

/// Takes the peer's share and AD, refuses invalid or identity shares, and derives the session.
/// Runs once, the scalar is zeroed afterwards whether it succeeds or not.
pub fn finish(cp: *CPace, peer_message: [message_length]u8, peer_ad: []const u8) Error!Session {
    if (cp.finished) return error.AlreadyFinished;
    cp.finished = true;
    defer secureZero(u8, &cp.y);

    var k = try sharedPoint(cp.y, peer_message);
    defer secureZero(u8, &k);

    const ya: *const [message_length]u8, const ada: []const u8, const yb: *const [message_length]u8, const adb: []const u8 = switch (cp.role) {
        .initiator => .{ &cp.public_share, cp.ad, &peer_message, peer_ad },
        .responder => .{ &peer_message, peer_ad, &cp.public_share, cp.ad },
    };

    var session: Session = undefined;
    var isk_hash = Sha512.init(.{});
    defer secureZero(u8, std.mem.asBytes(&isk_hash));
    updateLv(&isk_hash, dsi_isk);
    updateLv(&isk_hash, cp.sid);
    updateLv(&isk_hash, &k);
    transcriptIr(&isk_hash, ya, ada, yb, adb);
    isk_hash.final(&session.isk);

    var sid_hash = Sha512.init(.{});
    sid_hash.update(sid_output_label);
    transcriptIr(&sid_hash, ya, ada, yb, adb);
    sid_hash.final(&session.sid_output);

    var mac_key: [key_length]u8 = undefined;
    defer secureZero(u8, &mac_key);
    var mac_key_hash = Sha512.init(.{});
    defer secureZero(u8, std.mem.asBytes(&mac_key_hash));
    mac_key_hash.update(mac_label);
    mac_key_hash.update(cp.sid);
    mac_key_hash.update(&session.isk);
    mac_key_hash.final(&mac_key);

    const ta = confirmationTag(&mac_key, ya, ada);
    const tb = confirmationTag(&mac_key, yb, adb);
    session.tag, session.peer_tag = switch (cp.role) {
        .initiator => .{ ta, tb },
        .responder => .{ tb, ta },
    };
    return session;
}

/// Zeroes the scalar of an exchange that never reached `finish`.
pub fn deinit(cp: *CPace) void {
    secureZero(u8, &cp.y);
}

fn sampleScalar(io: std.Io) [scalar_length]u8 {
    var y: [scalar_length]u8 = undefined;
    io.random(&y);
    y[scalar_length - 1] &= scalar_top_mask;
    return y;
}

fn generator(prs: []const u8, ci: []const u8, sid: []const u8) Ristretto255 {
    var gen_hash = Sha512.init(.{});
    defer secureZero(u8, std.mem.asBytes(&gen_hash));
    generatorString(&gen_hash, prs, ci, sid);
    var gen_str_hash: [2 * Ristretto255.encoded_length]u8 = undefined;
    defer secureZero(u8, &gen_str_hash);
    gen_hash.final(&gen_str_hash);
    return Ristretto255.fromUniform(gen_str_hash);
}

/// The draft's generator_string with H.s_in_bytes of SHA-512, written into `sink`.
fn generatorString(sink: anytype, prs: []const u8, ci: []const u8, sid: []const u8) void {
    const zeros: [Sha512.block_length]u8 = @splat(0);
    const len_zpad = Sha512.block_length -| (1 + prependedLength(prs.len) + prependedLength(dsi.len));
    updateLv(sink, dsi);
    updateLv(sink, prs);
    updateLv(sink, zeros[0..len_zpad]);
    updateLv(sink, ci);
    updateLv(sink, sid);
}

/// The draft's scalar_mult_vfy that aborts instead of returning the identity.
fn sharedPoint(y: [scalar_length]u8, peer_message: [message_length]u8) Error![message_length]u8 {
    const peer = Ristretto255.fromBytes(peer_message) catch return error.InvalidEncoding;
    const k = (peer.mul(y) catch return error.IdentityElement).toBytes();
    // mul only refuses the Edwards identity, the draft aborts on the encoded Ristretto one.
    if (timingSafeEql([message_length]u8, k, identity_encoding)) return error.IdentityElement;
    return k;
}

fn confirmationTag(mac_key: *const [key_length]u8, y: *const [message_length]u8, ad: []const u8) [tag_length]u8 {
    var mac = HmacSha512.init(mac_key);
    defer secureZero(u8, std.mem.asBytes(&mac));
    updateLv(&mac, y);
    updateLv(&mac, ad);
    var tag: [tag_length]u8 = undefined;
    mac.final(&tag);
    return tag;
}

/// transcript_ir(Ya, ADa, Yb, ADb) = lv_cat(Ya, ADa) || lv_cat(Yb, ADb), written into `sink`.
fn transcriptIr(sink: anytype, ya: []const u8, ada: []const u8, yb: []const u8, adb: []const u8) void {
    updateLv(sink, ya);
    updateLv(sink, ada);
    updateLv(sink, yb);
    updateLv(sink, adb);
}

/// prepend_len(data) written into `sink`, lv_cat is one call per argument.
fn updateLv(sink: anytype, data: []const u8) void {
    var prefix: [max_leb128_length]u8 = undefined;
    sink.update(prefix[0..encodeLength(&prefix, data.len)]);
    sink.update(data);
}

fn encodeLength(out: *[max_leb128_length]u8, len: usize) usize {
    var rest = len;
    var i: usize = 0;
    while (true) {
        const low: u8 = @truncate(rest & 0x7f);
        rest >>= 7;
        out[i] = if (rest == 0) low else low | 0x80;
        i += 1;
        if (rest == 0) return i;
    }
}

fn prependedLength(len: usize) usize {
    var prefix: [max_leb128_length]u8 = undefined;
    return encodeLength(&prefix, len) + len;
}

const TestSink = struct {
    buf: [256]u8 = undefined,
    len: usize = 0,

    fn update(sink: *TestSink, data: []const u8) void {
        @memcpy(sink.buf[sink.len..][0..data.len], data);
        sink.len += data.len;
    }

    fn written(sink: *const TestSink) []const u8 {
        return sink.buf[0..sink.len];
    }
};

fn fromHexArray(comptime n: usize, hex: []const u8) ![n]u8 {
    var out: [n]u8 = undefined;
    if ((try std.fmt.hexToBytes(&out, hex)).len != n) return error.TestUnexpectedResult;
    return out;
}

fn expectHex(hex: []const u8, actual: []const u8) !void {
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualSlices(u8, try std.fmt.hexToBytes(&buf, hex), actual);
}

const test_prs = "Password";
const test_ci = "\x0bA_initiator\x0bB_responder";
const test_sid_hex = "7e4b4791d6a8ef019b936c79fb7f2c57";
const test_ya_hex = "da3d23700a9e5699258aef94dc060dfda5ebb61f02a5ea77fad53f4f" ++
    "f0976d08";
const test_yb_hex = "d2316b454718c35362d83d69df6320f38578ed5984651435e2949762" ++
    "d900b80d";
const test_big_ya_hex = "d6bac480f2c386c394efc7c47adb9925dcd2630b64f240c50f8d0eec" ++
    "482b9157";
const test_big_yb_hex = "3ea7e0b19560d7c0b0f5734f63b955286dfa8232b5ebe63324e2d9e7" ++
    "433f7258";
const test_k_hex = "80b69a8a76457ab6a4d7f887a4bf6b55a2f80ac19c333f917a05fc98" ++
    "87c8b40f";
const test_s_hex = "7cd0e075fa7955ba52c02759a6c90dbbfc10e6d40aea8d283e407d88" ++
    "cf538a05";

test "prepend_len and lv_cat match the draft's string vectors" {
    var range: [128]u8 = undefined;
    for (&range, 0..) |*b, i| b.* = @intCast(i);

    const cases = [_]struct { data: []const u8, hex: []const u8 }{
        .{ .data = "", .hex = "00" },
        .{ .data = "1234", .hex = "0431323334" },
        .{ .data = range[0..127], .hex = "7f000102030405060708090a0b0c0d0e0f101112131415161718191a1b" ++
            "1c1d1e1f202122232425262728292a2b2c2d2e2f303132333435363738" ++
            "393a3b3c3d3e3f404142434445464748494a4b4c4d4e4f505152535455" ++
            "565758595a5b5c5d5e5f606162636465666768696a6b6c6d6e6f707172" ++
            "737475767778797a7b7c7d7e" },
        .{ .data = range[0..128], .hex = "8001000102030405060708090a0b0c0d0e0f101112131415161718191a" ++
            "1b1c1d1e1f202122232425262728292a2b2c2d2e2f3031323334353637" ++
            "38393a3b3c3d3e3f404142434445464748494a4b4c4d4e4f5051525354" ++
            "55565758595a5b5c5d5e5f606162636465666768696a6b6c6d6e6f7071" ++
            "72737475767778797a7b7c7d7e7f" },
    };
    for (cases) |case| {
        var sink: TestSink = .{};
        updateLv(&sink, case.data);
        try expectHex(case.hex, sink.written());
    }

    var sink: TestSink = .{};
    for ([_][]const u8{ "1234", "5", "", "678" }) |arg| updateLv(&sink, arg);
    try expectHex("043132333401350003363738", sink.written());
}

test "transcript_ir matches the draft's vectors" {
    var first: TestSink = .{};
    transcriptIr(&first, "123", "PartyA", "234", "PartyB");
    try expectHex("03313233065061727479410332333406506172747942", first.written());

    var second: TestSink = .{};
    transcriptIr(&second, "3456", "PartyA", "2345", "PartyB");
    try expectHex("043334353606506172747941043233343506506172747942", second.written());
}

test "the generator matches the draft's ristretto255 vector" {
    const sid = try fromHexArray(16, test_sid_hex);
    try expectHex("0b415f696e69746961746f720b425f726573706f6e646572", test_ci);

    var sink: TestSink = .{};
    generatorString(&sink, test_prs, test_ci, &sid);
    try expectHex("11435061636552697374726574746f3235350850617373776f726464" ++
        "00000000000000000000000000000000000000000000000000000000" ++
        "00000000000000000000000000000000000000000000000000000000" ++
        "00000000000000000000000000000000000000000000000000000000" ++
        "00000000000000000000000000000000180b415f696e69746961746f" ++
        "720b425f726573706f6e646572107e4b4791d6a8ef019b936c79fb7f" ++
        "2c57", sink.written());

    var hash: [Sha512.digest_length]u8 = undefined;
    Sha512.hash(sink.written(), &hash, .{});
    try expectHex("da6d3ddc8802fca9058755ffd3ebde08a9c2c74945901a258482a288" ++
        "b6663af06bf645c93cd1c51512307199c80e84908916d983b34af772" ++
        "05f90851a657ee27", &hash);

    const g = generator(test_prs, test_ci, &sid);
    try expectHex("222b6b195fe84b1652badb6f6a3ae3d24341e7306967f0b8115b40d5" ++
        "698c7e56", &g.toBytes());
}

test "both roles match the draft's ristretto255 vectors" {
    const sid = try fromHexArray(16, test_sid_hex);
    const ya = try fromHexArray(scalar_length, test_ya_hex);
    const yb = try fromHexArray(scalar_length, test_yb_hex);
    var a = try initWithScalar(.initiator, test_prs, test_ci, &sid, "ADa", ya);
    var b = try initWithScalar(.responder, test_prs, test_ci, &sid, "ADb", yb);
    try expectHex(test_big_ya_hex, &a.message());
    try expectHex(test_big_yb_hex, &b.message());

    try expectHex(test_k_hex, &try sharedPoint(ya, b.message()));
    try expectHex(test_k_hex, &try sharedPoint(yb, a.message()));

    var a_session = try a.finish(b.message(), "ADb");
    defer a_session.deinit();
    var b_session = try b.finish(a.message(), "ADa");
    defer b_session.deinit();

    const isk_ir_hex = "b69effbf61b51d56401c0f65601abe428de8206feaaf0e32198896dc" ++
        "ae7b35cd2b38950a39dfd5d4a79164614c2984f7daa460b588c1e80c" ++
        "3fa2068af7900447";
    try expectHex(isk_ir_hex, &a_session.isk);
    try expectHex(isk_ir_hex, &b_session.isk);

    const sid_output_ir_hex = "bb1c449b35f0ea79a65c209f329a693d475e0ce2387bed9fe4b78f60" ++
        "b2a27c219813fb2cfe175ef40d2222d9261e66da7d78f7c55a303b1b" ++
        "8611dcdfab880c47";
    try expectHex(sid_output_ir_hex, &a_session.sid_output);
    try expectHex(sid_output_ir_hex, &b_session.sid_output);
}

test "scalar_mult_vfy matches the draft's valid input vector" {
    const s = try fromHexArray(scalar_length, test_s_hex);
    const x = try fromHexArray(message_length, "2c3c6b8c4f3800e7aef6864025b4ed79bd599117e427c41bd47d93d6" ++
        "54b4a51c");
    try expectHex("7c13645fe790a468f62c39beb7388e541d8405d1ade69d1778c5fe3e" ++
        "7f6b600e", &try sharedPoint(s, x));
}

test "the draft's invalid and identity shares are refused" {
    const s = try fromHexArray(scalar_length, test_s_hex);
    const y_i1 = try fromHexArray(message_length, "2b3c6b8c4f3800e7aef6864025b4ed79bd599117e427c41bd47d93d6" ++
        "54b4a51c");
    const y_i2 = identity_encoding;
    try std.testing.expectError(error.InvalidEncoding, sharedPoint(s, y_i1));
    try std.testing.expectError(error.IdentityElement, sharedPoint(s, y_i2));

    const cases = [_]struct { share: [message_length]u8, err: Error }{
        .{ .share = y_i1, .err = error.InvalidEncoding },
        .{ .share = y_i2, .err = error.IdentityElement },
    };
    for (cases) |case| {
        var cp = try initWithScalar(.responder, test_prs, test_ci, "", "", s);
        try std.testing.expectError(case.err, cp.finish(case.share, ""));
        try std.testing.expectEqual(@as([scalar_length]u8, @splat(0)), cp.y);
    }
}

test "both sides accept each other's confirmation tags" {
    const io = std.testing.io;
    var a = try init(io, .initiator, "123456", "tachytome test", "", "a");
    var b = try init(io, .responder, "123456", "tachytome test", "", "b");
    var a_session = try a.finish(b.message(), "b");
    defer a_session.deinit();
    var b_session = try b.finish(a.message(), "a");
    defer b_session.deinit();

    try std.testing.expectEqual(a_session.isk, b_session.isk);
    try a_session.verifyPeer(b_session.tag);
    try b_session.verifyPeer(a_session.tag);
    try std.testing.expectError(error.AuthenticationFailed, a_session.verifyPeer(a_session.tag));
}

test "a wrong PRS on one side fails the tag check" {
    const io = std.testing.io;
    var a = try init(io, .initiator, "123456", "tachytome test", "", "a");
    var b = try init(io, .responder, "123457", "tachytome test", "", "b");
    var a_session = try a.finish(b.message(), "b");
    defer a_session.deinit();
    var b_session = try b.finish(a.message(), "a");
    defer b_session.deinit();

    try std.testing.expectError(error.AuthenticationFailed, a_session.verifyPeer(b_session.tag));
    try std.testing.expectError(error.AuthenticationFailed, b_session.verifyPeer(a_session.tag));
}

test "finish runs once" {
    var a = try init(std.testing.io, .initiator, "123456", "", "", "");
    var b = try init(std.testing.io, .responder, "123456", "", "", "");
    var session = try a.finish(b.message(), "");
    defer session.deinit();
    try std.testing.expectError(error.AlreadyFinished, a.finish(b.message(), ""));
    b.deinit();
}
