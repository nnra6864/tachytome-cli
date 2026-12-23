//! A session between a host and a device: opening it with the paired key, the message types, pings, and
//! noticing a peer that went away (see "Handshake" and "Liveness" in doc/DESIGN.md).
//! Must not move while `run` runs.

const std = @import("std");
const Channel = @import("Channel.zig");
const constants = @import("constants.zig");
const keys = @import("keys.zig");
const pairing = @import("pairing.zig");
const wire = @import("wire.zig");

const Session = @This();
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// First byte of every frame's plaintext. 4 to 12 are the ones of `wire.Kind`.
const Type = enum(u8) { ping = 0, pong = 1, status = 2, unpair = 3, chunk = 13, _ };

/// The device's answer to the key id.
const Answer = enum(u8) { go_on = 0, unknown_key = 1, _ };

/// Part of a job's input or output.
pub const Chunk = struct {
    id: []const u8,
    offset: u64,
    data: []const u8,
};

/// What a peer sent, apart from pings, which are answered here. Slices are valid until the next message.
pub const Message = union(enum) {
    /// JSON of `device_status`.
    status: []const u8,
    /// The answer to a ping of ours took this long.
    rtt_ms: u32,
    /// The peer forgot the key and wants this side to do the same.
    unpair,
    /// About a job, `body` is the JSON `wire` describes.
    job: struct { kind: wire.Kind, body: []const u8 },
    chunk: Chunk,
};

/// `UnknownKey` is a device that no longer has this key, `Dropped` a peer that went silent.
pub const Error = error{ UnknownKey, BadAnswer, BadMessage, Dropped };

/// How long to wait before a ping and before giving up, shorter in tests.
pub const Timing = struct {
    ping_after_ms: i64 = constants.ping_after_ms,
    drop_after_ms: i64 = constants.drop_after_ms,
    unpair_wait_ms: i64 = constants.unpair_wait_ms,
    tick_ms: i64 = constants.tick_ms,
};

const ping_length = 8;
const never: i64 = std.math.minInt(i64);
const memory_length = Channel.scratch_length + 2 * constants.frame_max_bytes;
/// Type, length of the job id, the id, offset.
const chunk_header_max = 1 + 1 + constants.job_id_max_bytes + 8;

comptime {
    std.debug.assert(chunk_header_max + constants.chunk_max_bytes <= constants.frame_max_bytes);
}

gpa: Allocator,
io: Io,
channel: Channel,
memory: []u8,
receive_buffer: []u8,
send_buffer: []u8,
send_mutex: Io.Mutex = .init,
last_received_ms: std.atomic.Value(i64),
last_ping_ms: ?i64 = null,
unpair_sent_ms: std.atomic.Value(i64) = .init(never),
/// Set by `wakePump`.
pump_wake: Io.Event = .unset,
/// Only `chunkBuffer` touches it.
chunk_buffer: []u8 = &.{},
closing: std.atomic.Value(bool) = .init(false),
timing: Timing = .{},

/// The host's side: version hello, kind and key id, then the handshake. `reader` and `writer` must outlive
/// the session. Has no time limit of its own.
pub fn dial(gpa: Allocator, io: Io, reader: *Io.Reader, writer: *Io.Writer, own_name: []const u8, psk: [keys.psk_length]u8) !Session {
    const hello = try Channel.dialHello(reader, writer);
    const key_id = keys.id(psk);
    try writer.writeByte(constants.session_kind);
    try writer.writeAll(&key_id);
    try writeName(writer, own_name);
    try writer.flush();
    switch (@as(Answer, @fromBackingInt(reader.takeByte() catch |e| return hello.explain(e)))) {
        .go_on => {},
        .unknown_key => return error.UnknownKey,
        _ => return error.BadAnswer,
    }
    var name_buffer: [constants.name_max_bytes]u8 = undefined;
    const device_name = try readName(reader, &name_buffer);
    var prologue_buffer: [prologue_max]u8 = undefined;
    return open(gpa, io, reader, writer, prologue(&prologue_buffer, key_id, own_name, device_name), psk, Channel.initiate);
}

/// The device's side, called once the listener ran `Channel.acceptHello` and read `constants.session_kind`.
/// Finds the key the host names in `keys_dir` and stores it with the host's name in `peer`.
pub fn accept(gpa: Allocator, io: Io, reader: *Io.Reader, writer: *Io.Writer, own_name: []const u8, keys_dir: Io.Dir, peer: *keys.Found) !Session {
    const key_id = (try reader.takeArray(constants.key_id_length)).*;
    var name_buffer: [constants.name_max_bytes]u8 = undefined;
    const host_name = try readName(reader, &name_buffer);
    peer.* = try keys.find(io, keys_dir, key_id) orelse {
        try writer.writeByte(@backingInt(Answer.unknown_key));
        try writer.flush();
        return error.UnknownKey;
    };
    errdefer peer.deinit();
    try writer.writeByte(@backingInt(Answer.go_on));
    try writeName(writer, own_name);
    try writer.flush();
    var prologue_buffer: [prologue_max]u8 = undefined;
    return open(gpa, io, reader, writer, prologue(&prologue_buffer, key_id, host_name, own_name), peer.psk, Channel.respond);
}

/// Waits for the first ping of the host and answers it. Its handshake alone can be a recording of an earlier one,
/// only a frame shows that it has the key. Call it before `run`, has no time limit of its own.
pub fn awaitPing(s: *Session) !void {
    const frame = try s.channel.receive(s.receive_buffer);
    if (frame.len != 1 + ping_length or frame[0] != @backingInt(Type.ping)) return error.BadMessage;
    try s.send(.pong, frame[1..]);
}

/// Zeroes the session's keys and frees its buffers.
pub fn deinit(s: *Session) void {
    s.channel.deinit();
    s.gpa.free(s.memory);
    s.gpa.free(s.chunk_buffer);
    s.* = undefined;
}

/// Runs the session until it ends and returns why. Calls `owner`, an error from any of these ends the session:
/// - `handle(*Session, Message) !void` for every message.
/// - `tick(*Session) !void` about every `timing.tick_ms`, on another task, to send what is due.
/// - `pump(*Session) !void` after `wakePump`, on a third task, to send files, which may take long.
/// The first ping goes out right away, so the round trip time is known early.
pub fn run(s: *Session, owner: anytype) anyerror {
    const Loops = struct {
        fn listen(session: *Session, o: @TypeOf(owner)) anyerror {
            while (true) {
                const message = session.receive() catch |e| return e;
                o.handle(session, message) catch |e| return e;
            }
        }

        fn tend(session: *Session, o: @TypeOf(owner)) anyerror {
            while (true) {
                session.ping() catch |e| return e;
                o.tick(session) catch |e| return e;
                session.io.sleep(.fromMilliseconds(session.timing.tick_ms), .awake) catch |e| return e;
            }
        }

        fn pump(session: *Session, o: @TypeOf(owner)) anyerror {
            while (true) {
                session.pump_wake.wait(session.io) catch |e| return e;
                session.pump_wake.reset();
                o.pump(session) catch |e| return e;
            }
        }

        // Sends nothing itself: a peer that vanished can leave every other task stuck in a send.
        fn watch(session: *Session) anyerror {
            while (true) {
                if (session.closing.load(.acquire)) return error.Closed;
                if (session.isSilent()) return error.Dropped;
                session.io.sleep(.fromMilliseconds(session.timing.tick_ms), .awake) catch |e| return e;
            }
        }
    };
    const Outcome = union(enum) { listen: anyerror, tend: anyerror, pump: anyerror, watch: anyerror };
    var buffer: [4]Outcome = undefined;
    var select: Io.Select(Outcome) = .init(s.io, &buffer);
    defer select.cancelDiscard();
    select.concurrent(.listen, Loops.listen, .{ s, owner }) catch |e| return e;
    select.concurrent(.tend, Loops.tend, .{ s, owner }) catch |e| return e;
    select.concurrent(.pump, Loops.pump, .{ s, owner }) catch |e| return e;
    select.concurrent(.watch, Loops.watch, .{s}) catch |e| return e;
    return switch (select.await() catch |e| return e) {
        inline else => |reason| reason,
    };
}

/// Makes `run` return `error.Closed` soon, from any task.
pub fn close(s: *Session) void {
    s.closing.store(true, .release);
}

/// Has `owner.pump` called soon, from any task.
pub fn wakePump(s: *Session) void {
    s.pump_wake.set(s.io);
}

/// Room for a chunk read from a file. Only for `owner.pump`.
pub fn chunkBuffer(s: *Session) Allocator.Error![]u8 {
    if (s.chunk_buffer.len == 0) s.chunk_buffer = try s.gpa.alloc(u8, constants.chunk_max_bytes);
    return s.chunk_buffer;
}

/// Sends a message of `wire` as JSON.
pub fn sendJob(s: *Session, kind: wire.Kind, message: anytype) !void {
    const text = try wire.render(s.gpa, message);
    defer s.gpa.free(text);
    return s.sendJobText(kind, text);
}

/// Sends JSON of `wire` that is rendered already, empty for the kinds without a body.
pub fn sendJobText(s: *Session, kind: wire.Kind, text: []const u8) !void {
    return s.send(@fromBackingInt(@backingInt(kind)), text);
}

/// Sends part of a file of the job `id`, at most `constants.chunk_max_bytes`.
pub fn sendChunk(s: *Session, id: []const u8, offset: u64, data: []const u8) !void {
    var header: [chunk_header_max - 1]u8 = undefined;
    var writer: Io.Writer = .fixed(&header);
    try writer.writeByte(@intCast(id.len));
    try writer.writeAll(id);
    try writer.writeInt(u64, offset, .little);
    try s.sendParts(.chunk, writer.buffered(), data);
}

/// Sends the JSON of a status.
pub fn sendStatus(s: *Session, text: []const u8) !void {
    return s.send(.status, text);
}

/// Tells the peer to forget the key, once. It closes the connection when it did, `run` gives up waiting for
/// that after `timing.unpair_wait_ms`. Only call it from `tick`.
pub fn sendUnpair(s: *Session) !void {
    if (s.unpair_sent_ms.load(.monotonic) != never) return;
    s.unpair_sent_ms.store(s.nowMs(), .monotonic);
    try s.send(.unpair, "");
}

fn open(gpa: Allocator, io: Io, reader: *Io.Reader, writer: *Io.Writer, bound: []const u8, psk: [keys.psk_length]u8, comptime handshake: anytype) !Session {
    const memory = try gpa.alloc(u8, memory_length);
    errdefer gpa.free(memory);
    const buffers = memory[Channel.scratch_length..];
    return .{
        .gpa = gpa,
        .io = io,
        .channel = try handshake(io, reader, writer, memory[0..Channel.scratch_length], bound, psk),
        .memory = memory,
        .receive_buffer = buffers[0..constants.frame_max_bytes],
        .send_buffer = buffers[constants.frame_max_bytes..],
        .last_received_ms = .init(Io.Clock.awake.now(io).toMilliseconds()),
    };
}

fn receive(s: *Session) !Message {
    while (true) {
        const frame = try s.channel.receive(s.receive_buffer);
        s.last_received_ms.store(s.nowMs(), .monotonic);
        if (frame.len == 0) return error.BadMessage;
        const body = frame[1..];
        switch (@as(Type, @fromBackingInt(frame[0]))) {
            .ping => {
                if (body.len != ping_length) return error.BadMessage;
                try s.send(.pong, body);
            },
            .pong => {
                if (body.len != ping_length) return error.BadMessage;
                const sent_ms = std.mem.readInt(i64, body[0..ping_length], .little);
                return .{ .rtt_ms = std.math.cast(u32, s.nowMs() -| sent_ms) orelse return error.BadMessage };
            },
            .status => return .{ .status = body },
            .unpair => return .unpair,
            .chunk => return .{ .chunk = try readChunk(body) },
            // A newer peer may know more messages.
            _ => |other| if (std.enums.fromInt(wire.Kind, @backingInt(other))) |kind| {
                return .{ .job = .{ .kind = kind, .body = body } };
            },
        }
    }
}

fn readChunk(body: []const u8) !Chunk {
    var reader: Io.Reader = .fixed(body);
    const id = reader.take(reader.takeByte() catch return error.BadMessage) catch return error.BadMessage;
    const offset = reader.takeInt(u64, .little) catch return error.BadMessage;
    return .{ .id = id, .offset = offset, .data = reader.buffered() };
}

fn isSilent(s: *const Session) bool {
    const now_ms = s.nowMs();
    const unpair_sent_ms = s.unpair_sent_ms.load(.monotonic);
    if (unpair_sent_ms != never and now_ms - unpair_sent_ms >= s.timing.unpair_wait_ms) return true;
    return now_ms - s.last_received_ms.load(.monotonic) >= s.timing.drop_after_ms;
}

fn ping(s: *Session) !void {
    const now_ms = s.nowMs();
    const last_received_ms = s.last_received_ms.load(.monotonic);
    if (s.last_ping_ms) |last_ping_ms| {
        if (now_ms - @max(last_received_ms, last_ping_ms) < s.timing.ping_after_ms) return;
    }
    s.last_ping_ms = now_ms;
    var body: [ping_length]u8 = undefined;
    std.mem.writeInt(i64, &body, now_ms, .little);
    try s.send(.ping, &body);
}

fn send(s: *Session, kind: Type, body: []const u8) !void {
    return s.sendParts(kind, "", body);
}

/// All tasks of `run` send: pongs come from the one that receives.
fn sendParts(s: *Session, kind: Type, header: []const u8, body: []const u8) !void {
    const length = 1 + header.len + body.len;
    if (length > s.send_buffer.len) return error.FrameTooLarge;
    try s.send_mutex.lock(s.io);
    defer s.send_mutex.unlock(s.io);
    s.send_buffer[0] = @backingInt(kind);
    @memcpy(s.send_buffer[1..][0..header.len], header);
    @memcpy(s.send_buffer[1 + header.len ..][0..body.len], body);
    try s.channel.send(s.send_buffer[0..length]);
}

fn nowMs(s: *const Session) i64 {
    return Io.Clock.awake.now(s.io).toMilliseconds();
}

const prologue_max = constants.session_prologue_label.len + constants.key_id_length + 2 * (1 + constants.name_max_bytes);

/// Binds the handshake to what was said in the clear before it, so neither the id nor a name can be swapped.
fn prologue(buffer: *[prologue_max]u8, key_id: keys.Id, host_name: []const u8, device_name: []const u8) []const u8 {
    var writer: Io.Writer = .fixed(buffer);
    writer.writeAll(constants.session_prologue_label) catch unreachable;
    writer.writeAll(&key_id) catch unreachable;
    writeName(&writer, host_name) catch unreachable;
    writeName(&writer, device_name) catch unreachable;
    return writer.buffered();
}

fn writeName(writer: *Io.Writer, name: []const u8) Io.Writer.Error!void {
    try writer.writeByte(@intCast(name.len));
    try writer.writeAll(name);
}

fn readName(reader: *Io.Reader, buffer: *[constants.name_max_bytes]u8) ![]const u8 {
    const len = try reader.takeByte();
    if (len > buffer.len) return error.BadName;
    try reader.readSliceAll(buffer[0..len]);
    if (!pairing.validName(buffer[0..len])) return error.BadName;
    return buffer[0..len];
}

const test_psk: [keys.psk_length]u8 = @splat(7);

const test_chunk_offset: u64 = 1 << 40;

const quick: Timing = .{ .ping_after_ms = 50, .drop_after_ms = 300, .unpair_wait_ms = 200, .tick_ms = 5 };

/// One end of a loopback connection with the owner a session needs.
const TestEnd = struct {
    stream: Io.net.Stream,
    buffers: [2][1024]u8,
    reader: Io.net.Stream.Reader,
    writer: Io.net.Stream.Writer,
    session: Session,
    status: ?[]const u8 = null,
    leave: bool = false,
    send_chunk: bool = false,
    /// Keep sending chunks nobody reads.
    flood: bool = false,
    pongs: std.atomic.Value(u32) = .init(0),
    got_status: std.atomic.Value(bool) = .init(false),
    end_after_pongs: u32 = std.math.maxInt(u32),

    fn init(end: *TestEnd, stream: Io.net.Stream) void {
        const io = std.testing.io;
        end.* = .{ .stream = stream, .buffers = undefined, .reader = undefined, .writer = undefined, .session = undefined };
        end.reader = stream.reader(io, &end.buffers[0]);
        end.writer = stream.writer(io, &end.buffers[1]);
    }

    pub fn handle(end: *TestEnd, _: *Session, message: Message) !void {
        switch (message) {
            .status => |text| {
                try std.testing.expectEqualStrings("{}", text);
                end.got_status.store(true, .release);
            },
            .rtt_ms => if (end.pongs.fetchAdd(1, .monotonic) + 1 >= end.end_after_pongs) return error.Enough,
            .unpair => return error.Unpaired,
            .job => |job| {
                try std.testing.expectEqual(wire.Kind.listed, job.kind);
                try std.testing.expectEqual(0, job.body.len);
            },
            .chunk => |chunk| {
                try std.testing.expectEqualStrings("job", chunk.id);
                try std.testing.expectEqual(test_chunk_offset, chunk.offset);
                try std.testing.expectEqual(constants.chunk_max_bytes, chunk.data.len);
                return error.GotChunk;
            },
        }
    }

    pub fn pump(end: *TestEnd, s: *Session) !void {
        const buffer = try s.chunkBuffer();
        @memset(buffer, 1);
        while (true) {
            try s.sendChunk("job", test_chunk_offset, buffer);
            if (!end.flood) return;
        }
    }

    pub fn tick(end: *TestEnd, s: *Session) !void {
        if (end.send_chunk) {
            try s.sendJobText(.listed, "");
            s.wakePump();
        }
        end.send_chunk = false;
        if (end.leave) try s.sendUnpair();
        if (end.status) |text| try s.sendStatus(text);
        end.status = null;
    }

    fn runSession(end: *TestEnd) anyerror {
        return end.session.run(end);
    }

    fn close(end: *TestEnd) void {
        end.stream.close(std.testing.io);
    }
};

const TestLink = struct {
    server: Io.net.Server,
    tmp: std.testing.TmpDir,
    host: TestEnd,
    device: TestEnd,
    peer: keys.Found,

    fn init(link: *TestLink) !void {
        const io = std.testing.io;
        const any_port: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        link.server = try any_port.listen(io, .{});
        errdefer link.server.deinit(io);
        const target: Io.net.IpAddress = .{ .ip4 = .loopback(link.server.socket.address.getPort()) };
        link.host.init(try target.connect(io, .{ .mode = .stream }));
        link.device.init(try link.server.accept(io));
        link.tmp = std.testing.tmpDir(.{ .iterate = true });
    }

    fn deinit(link: *TestLink) void {
        link.server.deinit(std.testing.io);
        link.tmp.cleanup();
    }

    fn acceptDevice(link: *TestLink) anyerror!void {
        const reader = &link.device.reader.interface;
        const writer = &link.device.writer.interface;
        _ = try Channel.acceptHello(reader, writer);
        try std.testing.expectEqual(constants.session_kind, try reader.takeByte());
        link.device.session = try accept(std.testing.allocator, std.testing.io, reader, writer, "device", link.tmp.dir, &link.peer);
        link.device.session.timing = quick;
    }

    fn dialHost(link: *TestLink) anyerror!void {
        link.host.session = try dial(std.testing.allocator, std.testing.io, &link.host.reader.interface, &link.host.writer.interface, "host", test_psk);
        link.host.session.timing = quick;
    }

    fn open(link: *TestLink) !void {
        try keys.save(std.testing.io, link.tmp.dir, "my-host", test_psk);
        var accepting = try std.testing.io.concurrent(acceptDevice, .{link});
        try link.dialHost();
        try accepting.await(std.testing.io);
    }
};

test "a session carries a status, measures the round trip and stays up on pings alone" {
    const io = std.testing.io;
    var link: TestLink = undefined;
    try link.init();
    defer link.deinit();
    try link.open();
    defer link.host.session.deinit();
    defer link.device.session.deinit();
    try std.testing.expectEqualStrings("my-host", link.peer.name());
    link.device.status = "{}";
    // Ten rounds of pings are longer than the time a silent peer gets.
    link.host.end_after_pongs = 10;
    var device = try io.concurrent(TestEnd.runSession, .{&link.device});
    try std.testing.expectEqual(error.Enough, link.host.session.run(&link.host));
    try std.testing.expect(link.host.got_status.load(.acquire));
    link.host.close();
    try std.testing.expectEqual(error.EndOfStream, device.await(io));
    link.device.close();
}

test "a peer that goes silent is dropped" {
    var link: TestLink = undefined;
    try link.init();
    defer link.deinit();
    try link.open();
    defer link.host.session.deinit();
    defer link.device.session.deinit();
    defer link.host.close();
    defer link.device.close();
    try std.testing.expectEqual(error.Dropped, link.host.session.run(&link.host));
}

test "a whole chunk arrives with its job and offset" {
    const io = std.testing.io;
    var link: TestLink = undefined;
    try link.init();
    defer link.deinit();
    try link.open();
    defer link.host.session.deinit();
    defer link.device.session.deinit();
    defer link.host.close();
    link.host.send_chunk = true;
    var host = try io.concurrent(TestEnd.runSession, .{&link.host});
    try std.testing.expectEqual(error.GotChunk, link.device.session.run(&link.device));
    link.device.close();
    try std.testing.expect(host.await(io) != error.Dropped);
}

test "a peer that goes silent is dropped, also while a send to it is stuck" {
    var link: TestLink = undefined;
    try link.init();
    defer link.deinit();
    try link.open();
    defer link.host.session.deinit();
    defer link.device.session.deinit();
    defer link.host.close();
    defer link.device.close();
    link.host.send_chunk = true;
    link.host.flood = true;
    try std.testing.expectEqual(error.Dropped, link.host.session.run(&link.host));
}

test "an unpair reaches the peer, which closes" {
    const io = std.testing.io;
    var link: TestLink = undefined;
    try link.init();
    defer link.deinit();
    try link.open();
    defer link.host.session.deinit();
    defer link.device.session.deinit();
    defer link.host.close();
    link.host.leave = true;
    link.host.session.timing.unpair_wait_ms = 10_000;
    var host = try io.concurrent(TestEnd.runSession, .{&link.host});
    try std.testing.expectEqual(error.Unpaired, link.device.session.run(&link.device));
    link.device.close();
    const reason = host.await(io);
    try std.testing.expect(reason != error.Dropped);
}

test "a device without the key says so" {
    const io = std.testing.io;
    var link: TestLink = undefined;
    try link.init();
    defer link.deinit();
    defer link.host.close();
    defer link.device.close();
    var accepting = try io.concurrent(TestLink.acceptDevice, .{&link});
    try std.testing.expectError(error.UnknownKey, link.dialHost());
    try std.testing.expectError(error.UnknownKey, accepting.await(io));
}

test "names are bound to the handshake" {
    var a: [prologue_max]u8 = undefined;
    var b: [prologue_max]u8 = undefined;
    const key_id = keys.id(test_psk);
    try std.testing.expect(!std.mem.eql(u8, prologue(&a, key_id, "ab", "c"), prologue(&b, key_id, "a", "bc")));
    const longest: [constants.name_max_bytes]u8 = @splat('x');
    try std.testing.expectEqual(prologue_max, prologue(&a, key_id, &longest, &longest).len);
}
