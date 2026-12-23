//! Pairing in the running daemon (see "Pairing" in doc/DESIGN.md): the window `pair_code` opens, the
//! listener that runs while remote is on, the host side that `pair` and `ask` start, the request both users answer, `unpair`,
//! and `pairing.json`. The listener also takes the sessions of paired hosts. Requests call `openWindow`, `pair` and `unpair`, the main loop calls `poll`.
//! Must not move once a window or a pairing was started.

const std = @import("std");
const Ask = @import("Ask.zig");
const Capabilities = @import("Capabilities.zig");
const constants = @import("constants.zig");
const Guests = @import("Guests.zig");
const device_status = @import("device_status.zig");
const Hosts = @import("Hosts.zig");
const keys = @import("keys.zig");
const Listener = @import("Listener.zig");
const log = @import("log.zig");
const Pairer = @import("Pairer.zig");
const pairing_file = @import("pairing_file.zig");
const pairing_rules = @import("pairing.zig");
const peer_id = @import("peer_id.zig");
const tcp = @import("tcp.zig");
const Window = @import("Window.zig");

const Pairing = @This();
const Io = std.Io;
const secureZero = std.crypto.secureZero;

/// The latest attempt of either side, `pairing.json`'s `last`.
const Last = struct {
    at: i64,
    outcome: Window.Outcome,
    address_buffer: [constants.address_max_bytes]u8 = undefined,
    /// Null on the device side.
    address_length: ?usize = null,

    fn address(last: *const Last) ?[]const u8 {
        return last.address_buffer[0 .. last.address_length orelse return null];
    }
};

/// A finished pairing whose name has another key, waiting for `keep` or `takeKept`.
pub const Kept = struct {
    paired: pairing_rules.Paired,
    address_buffer: [constants.address_max_bytes]u8 = undefined,
    address_length: usize,

    /// What the device called itself.
    pub fn name(kept: *const Kept) []const u8 {
        return kept.paired.name();
    }

    /// Where it was paired.
    pub fn address(kept: *const Kept) []const u8 {
        return kept.address_buffer[0..kept.address_length];
    }

    /// Zeroes the key.
    pub fn deinit(kept: *Kept) void {
        kept.paired.deinit();
    }
};

io: Io,
keys_dir: Io.Dir,
own_name_buffer: [constants.name_max_bytes]u8,
own_name_length: u8,
own_id: peer_id.Id,
port: u16,
has_keys: bool,
/// Remote is on, see `setRemote`. Off, the port stays closed and nothing pairs.
remote: bool = false,
/// Keys were stored or deleted since the last `poll`.
keys_changed: bool = false,
hosts: Hosts,
window: Window = .{},
request: Ask = .{},
listener: ?Listener = null,
listen_retry_ms: ?i64 = null,
listen_warned: bool = false,
pairer: Pairer = .{},
last: ?Last = null,
kept: ?Kept = null,
dirty: bool = false,

/// Opens the keys folder in `daemon_dir` and reads this install's id, or makes one. `own_name` is copied, `port` 0 picks a free one (for tests).
/// Paired hosts leave their jobs with `guests`, which must outlive it.
pub fn init(gpa: std.mem.Allocator, io: Io, daemon_dir: Io.Dir, own_name: []const u8, port: u16, guests: *Guests) !Pairing {
    var keys_dir = try keys.openDir(io, daemon_dir);
    errdefer keys_dir.close(io);
    var p: Pairing = .{
        .io = io,
        .keys_dir = keys_dir,
        .own_name_buffer = undefined,
        .own_name_length = @intCast(own_name.len),
        .own_id = try peer_id.own(io, daemon_dir),
        .port = port,
        .has_keys = try keys.any(io, keys_dir),
        .hosts = .init(gpa, io, keys_dir, guests),
    };
    @memcpy(p.own_name_buffer[0..own_name.len], own_name);
    return p;
}

/// Closes the port, cancels a running pairing and zeroes the code.
pub fn deinit(p: *Pairing) void {
    if (p.listener) |*listener| listener.stop(p.io);
    p.hosts.deinit();
    p.pairer.deinit(p.io);
    if (p.kept) |*kept| kept.deinit();
    p.window.close(p.io);
    p.keys_dir.close(p.io);
    p.* = undefined;
}

/// The port from `TACHYTOME_PORT`'s `value` if it is one, else `constants.default_port`.
pub fn portFrom(value: ?[]const u8) u16 {
    const text = value orelse return constants.default_port;
    return tcp.parsePort(text) orelse {
        log.warn("{s} {s} is not a port, using {d}", .{ constants.port_env, text, constants.default_port });
        return constants.default_port;
    };
}

/// Turning it off closes the port with every connection on it, the window, a request and a running pairing. Keys stay.
pub fn setRemote(p: *Pairing, on: bool) void {
    p.remote = on;
    if (on) return;
    if (p.window.isActive(p.io)) {
        p.window.close(p.io);
        p.record(.{ .error_kind = .off }, null);
    }
    if (p.pairer.isRunning()) {
        var buffer: [constants.address_max_bytes]u8 = undefined;
        const device_address = buffer[0..p.pairer.address().len];
        @memcpy(device_address, p.pairer.address());
        const asked = p.pairer.ask != null;
        p.pairer.deinit(p.io);
        p.pairer = .{};
        if (asked) p.releaseRequest();
        p.record(.{ .error_kind = .off }, device_address);
    } else if (p.request.snapshot(p.io) != null) {
        p.record(.{ .error_kind = .off }, null);
    }
    p.closePort();
}

fn closePort(p: *Pairing) void {
    const listener = if (p.listener) |*l| l else return;
    listener.stop(p.io);
    p.listener = null;
    log.info("port {d} closed", .{p.port});
}

/// `pair_code`: opens the window with a fresh code, replacing an open one, and the port if it is closed.
/// A port that cannot be opened fails the window right away.
pub fn openWindow(p: *Pairing) void {
    if (!p.remote) return p.record(.{ .error_kind = .off }, null);
    p.window.openFresh(p.io, Io.Clock.awake.now(p.io).toMilliseconds(), Io.Clock.real.now(p.io).toSeconds());
    p.dirty = true;
    if (p.listener == null) p.listen() catch |e| {
        log.warn("cannot open pairing, port {d}: {t}", .{ p.port, e });
        p.window.close(p.io);
        p.record(.{ .error_kind = .failed }, null);
        return;
    };
    log.info("pairing open for {d} s", .{constants.pair_window_s});
}

/// `pair`: starts pairing with the device at `device_address`. Refused while another pairing runs.
pub fn pair(p: *Pairing, device_address: []const u8, code: []const u8) void {
    if (!p.remote) return p.record(.{ .error_kind = .off }, if (device_address.len > constants.address_max_bytes) "" else device_address);
    _ = p.startPairer(device_address, .{ .code = code });
}

/// `ask`: asks the device at `device_address` to pair, both users answer. Refused while another request or pairing runs.
pub fn askDevice(p: *Pairing, device_address: []const u8) void {
    if (!p.remote) return p.record(.{ .error_kind = .off }, if (device_address.len > constants.address_max_bytes) "" else device_address);
    if (!p.request.claim(p.io, false, Io.Clock.awake.now(p.io).toMilliseconds())) {
        log.info("not asking {s}, another request runs", .{device_address});
        return p.record(.{ .error_kind = .busy }, if (device_address.len > constants.address_max_bytes) "" else device_address);
    }
    if (!p.startPairer(device_address, .{ .ask = &p.request })) p.releaseRequest();
}

/// `ask_answer`: the user's yes or no to the request `id`.
pub fn answerAsk(p: *Pairing, id: []const u8, yes: bool) void {
    if (!p.request.give(p.io, id, yes)) log.info("ask_answer: that request is gone", .{});
}

fn releaseRequest(p: *Pairing) void {
    p.request.release(p.io, Io.Clock.awake.now(p.io).toMilliseconds(), null);
}

/// False when it couldn't start, `last` says why.
fn startPairer(p: *Pairing, device_address: []const u8, how: Pairer.How) bool {
    p.pairer.start(p.io, p.keys_dir, p.ownName(), p.own_id, device_address, how) catch |e| {
        log.info("not pairing with {s}: {t}", .{ device_address, e });
        const kind: pairing_file.Error = switch (e) {
            error.Busy => .busy,
            error.BadCode => .wrong_code,
            error.BadAddress => .unreachable_host,
            error.ConcurrencyUnavailable => .failed,
        };
        p.record(.{ .error_kind = kind }, if (e == error.BadAddress) "" else device_address);
        return false;
    };
    log.info("pairing with {s}", .{device_address});
    return true;
}

/// `pair_keep`: stores the key whose name was taken as `to`. Its own name replaces the key that is there, any
/// other name must be free. When it can't be stored it still waits.
pub fn keep(p: *Pairing, to: []const u8) void {
    const kept = if (p.kept) |*kept| kept else return log.info("pair_keep: no pairing waits", .{});
    p.store(kept, to) catch |e| {
        log.warn("cannot keep the key of {s} as {s}: {t}", .{ kept.name(), to, e });
        const kind: pairing_file.Error = if (e == error.NameTaken) .name_taken else .failed;
        return p.record(.{ .error_kind = kind }, kept.address());
    };
    log.info("paired with device {s} at {s}, called {s}", .{ kept.name(), kept.address(), to });
    p.record(.ok(to), kept.address());
    kept.deinit();
    p.kept = null;
    p.has_keys = true;
    p.keys_changed = true;
}

fn store(p: *Pairing, kept: *const Kept, to: []const u8) !void {
    if (!std.mem.eql(u8, to, kept.name())) {
        if (try keys.load(p.io, p.keys_dir, to)) |found| {
            var other = found;
            secureZero(u8, &other);
            return error.NameTaken;
        }
    }
    try keys.savePaired(p.io, p.keys_dir, to, &kept.paired);
}

/// `pair_drop`: gives up the key whose name was taken, null if there is none. The device still has it and should
/// be told. The caller calls `deinit`.
pub fn takeKept(p: *Pairing) ?Kept {
    const kept = p.kept orelse return null;
    p.kept.?.deinit();
    p.kept = null;
    p.dirty = true;
    return kept;
}

/// `unpair`: forgets the key of `name`, and tells it to do the same if it is connected as a host.
pub fn unpair(p: *Pairing, name: []const u8) void {
    p.hosts.unpair(name);
    const existed = keys.remove(p.io, p.keys_dir, name) catch |e| {
        log.warn("cannot unpair {s}: {t}", .{ name, e });
        return;
    };
    if (existed) log.info("unpaired {s}", .{name}) else log.info("unpair: no key for {s}", .{name});
    p.refreshKeys();
}

/// `rename`: moves the key of `name` to `to`. False when that isn't possible, true also when there is no key.
pub fn rename(p: *Pairing, name: []const u8, to: []const u8) bool {
    // A device in the list may be called anything, only a name a peer can have has a key.
    if (!pairing_rules.validName(name)) return true;
    const existed = keys.rename(p.io, p.keys_dir, name, to) catch |e| {
        log.warn("cannot rename {s} to {s}: {t}", .{ name, to, e });
        return false;
    };
    if (!existed) return true;
    p.hosts.rename(name, to);
    p.keys_changed = true;
    return true;
}

/// What the peer now called `name` called itself when it paired, null if that isn't known.
pub fn ownNameOf(p: *Pairing, name: []const u8, out: *[constants.name_max_bytes]u8) ?[]const u8 {
    if (!pairing_rules.validName(name)) return null;
    return keys.ownNameOf(p.io, p.keys_dir, name, out) catch |e| {
        log.warn("cannot read the key of {s}: {t}", .{ name, e });
        return null;
    };
}

/// Call after keys were deleted elsewhere.
pub fn refreshKeys(p: *Pairing) void {
    p.keys_changed = true;
    p.has_keys = keys.any(p.io, p.keys_dir) catch |e| {
        log.warn("cannot list {s}: {t}", .{ constants.keys_dir_name, e });
        return;
    };
}

/// Tells the paired hosts what the `workers` can do, when that changed.
pub fn publish(p: *Pairing, caps: Capabilities, profile: device_status.Profile) void {
    p.hosts.publish(caps, profile) catch |e| log.warn("cannot tell the hosts this device's status: {t}", .{e});
}

/// Call every tick: closes a window whose time is up, takes finished pairings of both sides, opens the port, and rewrites `pairing.json` in `dir` when something changed. Returns true when keys
/// were stored or deleted since the last call.
pub fn poll(p: *Pairing, dir: Io.Dir, now_ms: i64) bool {
    if (p.window.expire(p.io, now_ms)) {
        p.dirty = true;
        log.info("pairing closed, time is up", .{});
    }
    if (p.window.takeOutcome(p.io)) |outcome| p.takeHost(outcome);
    if (p.request.takeOutcome(p.io)) |outcome| {
        // It paired, so nobody needs the code any more.
        if (outcome.error_kind == null) p.window.close(p.io);
        p.takeHost(outcome);
    }
    if (p.pairer.poll(p.io)) |result| {
        if (p.pairer.ask != null) p.releaseRequest();
        const device_address = p.pairer.address();
        if (p.pairer.takeKept()) |found| {
            var paired = found;
            defer paired.deinit();
            log.info("device {s} at {s} paired, but another one has that name", .{ result.outcome.name(), device_address });
            p.kept = .{ .paired = paired, .address_length = device_address.len };
            @memcpy(p.kept.?.address_buffer[0..device_address.len], device_address);
        } else if (result.outcome.error_kind) |kind| {
            log.info("pairing with {s} failed: {t}, {t}", .{ device_address, kind, result.reason orelse error.Unknown });
        } else {
            log.info("paired with device {s} at {s}", .{ result.outcome.name(), device_address });
            p.has_keys = true;
            p.keys_changed = true;
        }
        p.record(result.outcome, device_address);
    }
    if (p.hosts.takeKeysChanged()) p.refreshKeys();
    p.updateListener(now_ms);
    if (p.request.takeDirty(p.io)) p.dirty = true;
    if (p.dirty) p.save(dir);
    defer p.keys_changed = false;
    return p.keys_changed;
}

/// A host paired with this device, or failed to.
fn takeHost(p: *Pairing, outcome: Window.Outcome) void {
    if (outcome.error_kind) |kind| {
        log.info("a host failed to pair: {t}", .{kind});
    } else {
        log.info("paired with host {s}", .{outcome.name()});
        p.has_keys = true;
        p.keys_changed = true;
    }
    p.record(outcome, null);
}

/// True while a window is open, or a request or a pairing runs, which keeps an idle-exit daemon running.
pub fn isBusy(p: *Pairing) bool {
    return p.request.isActive(p.io) or p.window.isActive(p.io) or p.pairer.isRunning();
}

/// The name this machine pairs under.
pub fn ownName(p: *const Pairing) []const u8 {
    return p.own_name_buffer[0..p.own_name_length];
}

fn updateListener(p: *Pairing, now_ms: i64) void {
    if (!p.remote or p.listener != null) return;
    if (p.listen_retry_ms) |at| if (now_ms < at) return;
    p.listen() catch |e| {
        if (!p.listen_warned) log.warn("cannot listen on port {d}: {t}, trying again", .{ p.port, e });
        p.listen_warned = true;
        p.listen_retry_ms = now_ms + constants.listen_retry_ms;
    };
}

fn listen(p: *Pairing) !void {
    p.listener = @as(Listener, undefined);
    p.listener.?.start(p.io, p.port, &p.window, &p.request, &p.hosts, p.keys_dir, p.ownName(), p.own_id) catch |e| {
        p.listener = null;
        return e;
    };
    p.listen_retry_ms = null;
    p.listen_warned = false;
    log.info("listening on port {d}", .{p.listener.?.port()});
}

fn record(p: *Pairing, outcome: Window.Outcome, device_address: ?[]const u8) void {
    var last: Last = .{ .at = Io.Clock.real.now(p.io).toSeconds(), .outcome = outcome };
    if (device_address) |text| {
        @memcpy(last.address_buffer[0..text.len], text);
        last.address_length = text.len;
    }
    p.last = last;
    p.dirty = true;
}

fn save(p: *Pairing, dir: Io.Dir) void {
    p.dirty = false;
    var code: [Window.code_length]u8 = undefined;
    defer secureZero(u8, &code);
    const window = p.window.snapshot(p.io, &code);
    const view = p.request.snapshot(p.io);
    const request: ?pairing_file.Request = if (view) |*v| .{
        .id = &v.id,
        .name = v.name(),
        .address = if (v.incoming) null else p.pairer.address(),
        .number = &v.number,
        .until = v.until,
        .incoming = v.incoming,
        .answered = v.answered,
    } else null;
    const last: ?pairing_file.Last = if (p.last) |*l| .{
        .at = l.at,
        .name = l.outcome.name(),
        .address = l.address(),
        .ok = l.outcome.error_kind == null,
        .error_kind = l.outcome.error_kind,
    } else null;
    const taken: ?pairing_file.Taken = if (p.kept) |*kept| .{ .name = kept.name(), .address = kept.address() } else null;
    pairing_file.write(p.io, dir, window, request, taken, last) catch |e| log.warn("could not write {s}: {t}", .{ constants.pairing_name, e });
}

const TestSide = struct {
    tmp: std.testing.TmpDir,
    guests: Guests,
    pairing: Pairing,

    fn init(side: *TestSide, name: []const u8, port: u16) !void {
        side.tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer side.tmp.cleanup();
        side.guests = try .init(std.testing.allocator, std.testing.io, side.tmp.dir);
        errdefer side.guests.deinit();
        side.pairing = try Pairing.init(std.testing.allocator, std.testing.io, side.tmp.dir, name, port, &side.guests);
        side.pairing.setRemote(true);
    }

    fn deinit(side: *TestSide) void {
        side.pairing.deinit();
        side.guests.deinit();
        side.tmp.cleanup();
    }

    fn poll(side: *TestSide) void {
        _ = side.pairing.poll(side.tmp.dir, Io.Clock.awake.now(std.testing.io).toMilliseconds());
    }

    fn file(side: *TestSide, buf: []u8) ![]u8 {
        return side.tmp.dir.readFile(std.testing.io, constants.pairing_name, buf);
    }

    fn code(side: *TestSide) [Window.code_length]u8 {
        var buf: [Window.code_length]u8 = undefined;
        _ = side.pairing.window.snapshot(std.testing.io, &buf).?;
        return buf;
    }

    fn address(side: *TestSide, buf: []u8) ![]u8 {
        return std.fmt.bufPrint(buf, "127.0.0.1:{d}", .{side.pairing.listener.?.port()});
    }
};

/// Polls both sides until both have a `last` and the device's window is closed.
fn pollUntilDone(device: *TestSide, host: *TestSide) !void {
    var rounds: usize = 0;
    while (host.pairing.last == null or device.pairing.last == null or device.pairing.window.isActive(std.testing.io)) : (rounds += 1) {
        if (rounds > 4000) return error.TestTimeout;
        device.poll();
        host.poll();
        try std.testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    device.poll();
    host.poll();
}

test "with remote off nothing listens or pairs, and turning it off closes what is open" {
    var device: TestSide = undefined;
    try device.init("device", 0);
    defer device.deinit();
    const p = &device.pairing;
    var buf: [pairing_file.buffer_size]u8 = undefined;
    try keys.save(std.testing.io, p.keys_dir, "host", @splat(3));
    p.refreshKeys();
    p.openWindow();
    device.poll();
    try std.testing.expect(p.listener != null);

    p.setRemote(false);
    try std.testing.expectEqual(null, p.listener);
    try std.testing.expect(!p.isBusy());
    device.poll();
    try std.testing.expectEqual(null, p.listener);
    try std.testing.expect(contains(try device.file(&buf), "\"code\":null"));
    try std.testing.expect(contains(try device.file(&buf), "\"error\":\"off\""));

    p.openWindow();
    try std.testing.expect(!p.isBusy());
    p.pair("127.0.0.1:1", "123456");
    try std.testing.expect(!p.isBusy());
    device.poll();
    try std.testing.expect(contains(try device.file(&buf), "\"address\":\"127.0.0.1:1\",\"ok\":false,\"error\":\"off\""));

    // The key is still there, so the port opens again.
    p.setRemote(true);
    device.poll();
    try std.testing.expect(p.listener != null);
}

test "turning remote off ends a running pairing" {
    var silent = try (Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(std.testing.io, .{});
    defer silent.deinit(std.testing.io);
    var host: TestSide = undefined;
    try host.init("host", 0);
    defer host.deinit();
    var buffer: [32]u8 = undefined;
    host.pairing.pair(try std.fmt.bufPrint(&buffer, "127.0.0.1:{d}", .{silent.socket.address.getPort()}), "123456");
    try std.testing.expect(host.pairing.isBusy());
    host.pairing.setRemote(false);
    try std.testing.expect(!host.pairing.isBusy());
    try std.testing.expectEqual(.off, host.pairing.last.?.outcome.error_kind.?);
}

fn contains(text: []const u8, part: []const u8) bool {
    return std.mem.find(u8, text, part) != null;
}

test "two daemons pair through the listener and both keep the key" {
    const io = std.testing.io;
    var device: TestSide = undefined;
    try device.init("device", 0);
    defer device.deinit();
    var host: TestSide = undefined;
    try host.init("host", 0);
    defer host.deinit();
    device.poll();
    try std.testing.expect(device.pairing.listener != null);

    device.pairing.openWindow();
    try std.testing.expect(device.pairing.isBusy());
    var address_buf: [32]u8 = undefined;
    var code = device.code();
    host.pairing.pair(try device.address(&address_buf), &code);
    try pollUntilDone(&device, &host);

    const host_key = (try keys.load(io, host.pairing.keys_dir, "device")).?;
    const device_key = (try keys.load(io, device.pairing.keys_dir, "host")).?;
    try std.testing.expectEqualSlices(u8, &host_key, &device_key);
    var buf: [pairing_file.buffer_size]u8 = undefined;
    const device_file = try device.file(&buf);
    try std.testing.expect(contains(device_file, "\"code\":null"));
    try std.testing.expect(contains(device_file, "\"name\":\"host\",\"address\":null,\"ok\":true"));
    const host_file = try host.file(&buf);
    try std.testing.expect(contains(host_file, "\"name\":\"device\",\"address\":\"127.0.0.1:"));
    try std.testing.expect(contains(host_file, "\"ok\":true,\"error\":null"));
    try std.testing.expect(device.pairing.listener != null);
    try std.testing.expect(!device.pairing.isBusy());
    try std.testing.expect(!host.pairing.isBusy());
}

test "a name that has a key is never overwritten without asking" {
    const io = std.testing.io;
    var device: TestSide = undefined;
    try device.init("localhost", 0);
    defer device.deinit();
    var host: TestSide = undefined;
    try host.init("host", 0);
    defer host.deinit();
    const old: [keys.psk_length]u8 = @splat(7);
    const dir = host.pairing.keys_dir;
    try keys.save(io, dir, "localhost", old);
    try keys.save(io, dir, "nas", old);
    device.pairing.openWindow();
    var address_buf: [32]u8 = undefined;
    var code = device.code();
    host.pairing.pair(try device.address(&address_buf), &code);
    try pollUntilDone(&device, &host);

    var buf: [pairing_file.buffer_size]u8 = undefined;
    const text = try host.file(&buf);
    try std.testing.expect(contains(text, "\"taken\":{\"name\":\"localhost\",\"address\":\"127.0.0.1:"));
    try std.testing.expect(contains(text, "\"ok\":false,\"error\":\"name_taken\""));
    try std.testing.expectEqualSlices(u8, &old, &(try keys.load(io, dir, "localhost")).?);
    const new = (try keys.load(io, device.pairing.keys_dir, "host")).?;

    // Neither a third device's name nor a bad one, the key still waits after that.
    host.pairing.keep("nas");
    try std.testing.expectEqual(.name_taken, host.pairing.last.?.outcome.error_kind.?);
    host.pairing.keep("my phone");
    try std.testing.expectEqualSlices(u8, &old, &(try keys.load(io, dir, "nas")).?);
    host.pairing.keep("phone");
    host.poll();
    try std.testing.expect(contains(try host.file(&buf), "\"taken\":null,\"last\""));
    try std.testing.expectEqualSlices(u8, &new, &(try keys.load(io, dir, "phone")).?);
    try std.testing.expectEqualSlices(u8, &old, &(try keys.load(io, dir, "localhost")).?);
    var name_buf: [constants.name_max_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("localhost", host.pairing.ownNameOf("phone", &name_buf).?);
    host.pairing.keep("again");
    try std.testing.expectEqual(null, try keys.load(io, dir, "again"));
}

/// Pairs `host` with `device` and waits for both.
fn pairSides(device: *TestSide, host: *TestSide) !void {
    device.pairing.last = null;
    host.pairing.last = null;
    device.pairing.openWindow();
    var address_buf: [32]u8 = undefined;
    var code = device.code();
    host.pairing.pair(try device.address(&address_buf), &code);
    try pollUntilDone(device, host);
}

fn expectSharedKey(a: *TestSide, a_name: []const u8, b: *TestSide, b_name: []const u8) !void {
    const one = (try keys.load(std.testing.io, a.pairing.keys_dir, a_name)).?;
    const two = (try keys.load(std.testing.io, b.pairing.keys_dir, b_name)).?;
    try std.testing.expectEqualSlices(u8, &one, &two);
}

fn countKeys(side: *TestSide) !usize {
    var it = side.pairing.keys_dir.iterate();
    var count: usize = 0;
    while (try it.next(std.testing.io)) |_| count += 1;
    return count;
}

test "the same two pairing again get a new key under the names they have, in either direction" {
    const io = std.testing.io;
    var device: TestSide = undefined;
    try device.init("localhost", 0);
    defer device.deinit();
    var host: TestSide = undefined;
    try host.init("host", 0);
    defer host.deinit();
    try pairSides(&device, &host);
    const first = (try keys.load(io, host.pairing.keys_dir, "localhost")).?;
    try std.testing.expect(host.pairing.rename("localhost", "phone"));
    try std.testing.expect(device.pairing.rename("host", "desktop"));

    try pairSides(&device, &host);
    try std.testing.expect(host.pairing.last.?.outcome.error_kind == null);
    try std.testing.expectEqualStrings("phone", host.pairing.last.?.outcome.name());
    try expectSharedKey(&host, "phone", &device, "desktop");
    try std.testing.expect(!std.mem.eql(u8, &first, &(try keys.load(io, host.pairing.keys_dir, "phone")).?));

    try pairSides(&host, &device);
    try std.testing.expectEqualStrings("desktop", device.pairing.last.?.outcome.name());
    try expectSharedKey(&host, "phone", &device, "desktop");
    try std.testing.expectEqual(1, try countKeys(&host));
    try std.testing.expectEqual(1, try countKeys(&device));
}

test "two hosts with the same name both pair with a device, the second is called by its id there" {
    var device: TestSide = undefined;
    try device.init("phone", 0);
    defer device.deinit();
    var hosts: [2]TestSide = undefined;
    try hosts[0].init("desktop", 0);
    defer hosts[0].deinit();
    try hosts[1].init("desktop", 0);
    defer hosts[1].deinit();
    for (&hosts) |*host| {
        try pairSides(&device, host);
        try std.testing.expectEqualStrings("desktop", device.pairing.last.?.outcome.name());
    }
    const second = peer_id.toHex(hosts[1].pairing.own_id);
    for (0..2) |_| {
        try expectSharedKey(&hosts[0], "phone", &device, "desktop");
        try expectSharedKey(&hosts[1], "phone", &device, &second);
        try std.testing.expectEqual(2, try countKeys(&device));
        try pairSides(&device, &hosts[1]);
    }
}

test "a wrong code closes the device's window and the host hears wrong_code" {
    var device: TestSide = undefined;
    try device.init("device", 0);
    defer device.deinit();
    var host: TestSide = undefined;
    try host.init("host", 0);
    defer host.deinit();
    device.pairing.openWindow();
    var address_buf: [32]u8 = undefined;
    var code = device.code();
    code[0] = if (code[0] == '9') '0' else code[0] + 1;
    host.pairing.pair(try device.address(&address_buf), &code);
    try pollUntilDone(&device, &host);

    try std.testing.expectEqual(.wrong_code, host.pairing.last.?.outcome.error_kind.?);
    try std.testing.expectEqual(.failed, device.pairing.last.?.outcome.error_kind.?);
    var buf: [pairing_file.buffer_size]u8 = undefined;
    try std.testing.expect(contains(try host.file(&buf), "\"error\":\"wrong_code\""));
    try std.testing.expect(contains(try device.file(&buf), "\"code\":null"));
    try std.testing.expect(!device.pairing.has_keys);
    try std.testing.expect(!host.pairing.has_keys);
}

test "a port in use fails the window" {
    const io = std.testing.io;
    const any_port: Io.net.IpAddress = .{ .ip4 = .unspecified(0) };
    var taken = try any_port.listen(io, .{});
    defer taken.deinit(io);
    var device: TestSide = undefined;
    try device.init("device", taken.socket.address.getPort());
    defer device.deinit();
    device.pairing.openWindow();
    try std.testing.expectEqual(null, device.pairing.listener);
    try std.testing.expectEqual(.failed, device.pairing.last.?.outcome.error_kind.?);
    try std.testing.expect(!device.pairing.isBusy());
    device.poll();
    var buf: [pairing_file.buffer_size]u8 = undefined;
    try std.testing.expect(contains(try device.file(&buf), "\"code\":null"));
}

test "a second pair while one runs is refused as busy" {
    var host: TestSide = undefined;
    try host.init("host", 0);
    defer host.deinit();
    host.pairing.pair("192.0.2.1", "123456");
    host.pairing.pair("192.0.2.2", "123456");
    try std.testing.expectEqual(.busy, host.pairing.last.?.outcome.error_kind.?);
    try std.testing.expectEqualStrings("192.0.2.2", host.pairing.last.?.address().?);
    try std.testing.expect(host.pairing.isBusy());
}

test "unpair forgets the key" {
    const io = std.testing.io;
    var side: TestSide = undefined;
    try side.init("host", 0);
    defer side.deinit();
    try keys.save(io, side.pairing.keys_dir, "phone", @splat(7));
    side.pairing.has_keys = true;
    side.pairing.unpair("phone");
    try std.testing.expectEqual(null, try keys.load(io, side.pairing.keys_dir, "phone"));
    try std.testing.expect(!side.pairing.has_keys);
}

/// Asks `device` from `host` and polls until both show the request.
fn askSides(device: *TestSide, host: *TestSide) !void {
    device.pairing.last = null;
    host.pairing.last = null;
    device.poll();
    var address_buf: [32]u8 = undefined;
    host.pairing.askDevice(try device.address(&address_buf));
    for (0..2000) |_| {
        device.poll();
        host.poll();
        if (shownBy(device) != null and shownBy(host) != null) {
            // One of them may have come after its poll, this writes it to the file.
            device.poll();
            host.poll();
            return;
        }
        try std.testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    return error.TestTimeout;
}

fn shownBy(side: *TestSide) ?Ask.View {
    return side.pairing.request.snapshot(std.testing.io);
}

fn answerBy(side: *TestSide, yes: bool) void {
    side.pairing.answerAsk(&shownBy(side).?.id, yes);
}

const AskEnd = struct { host: ?pairing_file.Error, device: ?pairing_file.Error };

/// Polls until neither side has a request, returns how it ended for each.
fn pollUntilAnswered(device: *TestSide, host: *TestSide) !AskEnd {
    for (0..2000) |_| {
        device.poll();
        host.poll();
        if (device.pairing.last != null and host.pairing.last != null and !device.pairing.isBusy() and !host.pairing.isBusy()) break;
        try std.testing.io.sleep(.fromMilliseconds(5), .awake);
    } else return error.TestTimeout;
    device.poll();
    host.poll();
    return .{ .host = host.pairing.last.?.outcome.error_kind, .device = device.pairing.last.?.outcome.error_kind };
}

test "a request shows the same number on both sides and pairs once both said yes, whoever is first" {
    for ([_]bool{ true, false }) |host_first| {
        var device: TestSide = undefined;
        try device.init("device", 0);
        defer device.deinit();
        var host: TestSide = undefined;
        try host.init("host", 0);
        defer host.deinit();
        device.pairing.openWindow();
        try askSides(&device, &host);
        const at_host = shownBy(&host).?;
        const at_device = shownBy(&device).?;
        try std.testing.expectEqualStrings(&at_host.number, &at_device.number);
        try std.testing.expectEqualStrings("device", at_host.name());
        try std.testing.expectEqualStrings("host", at_device.name());
        try std.testing.expect(at_device.incoming and !at_host.incoming);
        var buf: [pairing_file.buffer_size]u8 = undefined;
        try std.testing.expect(contains(try host.file(&buf), "\"name\":\"device\",\"address\":\"127.0.0.1:"));
        try std.testing.expect(contains(try device.file(&buf), "\"incoming\":true,\"answered\":false"));

        answerBy(if (host_first) &host else &device, true);
        for (0..20) |_| {
            device.poll();
            host.poll();
            try std.testing.io.sleep(.fromMilliseconds(5), .awake);
        }
        try std.testing.expectEqual(0, try countKeys(&host));
        try std.testing.expectEqual(0, try countKeys(&device));
        try std.testing.expect(contains(try (if (host_first) &host else &device).file(&buf), "\"answered\":true"));

        answerBy(if (host_first) &device else &host, true);
        const end = try pollUntilAnswered(&device, &host);
        try std.testing.expectEqual(null, end.host);
        try std.testing.expectEqual(null, end.device);
        try expectSharedKey(&host, "device", &device, "host");
        try std.testing.expect(contains(try device.file(&buf), "\"code\":null,\"until\":null,\"request\":null"));
    }
}

test "a no on either side, also after a yes, ends the request on both and stores nothing" {
    const Case = struct { device: ?bool, host: ?bool, host_takes_back: bool = false };
    for ([_]Case{
        .{ .device = false, .host = null },
        .{ .device = null, .host = false },
        .{ .device = false, .host = true },
        .{ .device = true, .host = false },
        .{ .device = null, .host = true, .host_takes_back = true },
    }) |case| {
        var device: TestSide = undefined;
        try device.init("device", 0);
        defer device.deinit();
        var host: TestSide = undefined;
        try host.init("host", 0);
        defer host.deinit();
        try askSides(&device, &host);
        if (case.host) |yes| answerBy(&host, yes);
        if (case.host_takes_back) {
            try std.testing.io.sleep(.fromMilliseconds(50), .awake);
            answerBy(&host, false);
        }
        if (case.device) |yes| if (shownBy(&device) != null) answerBy(&device, yes);
        const end = try pollUntilAnswered(&device, &host);
        try std.testing.expectEqual(.declined, end.host.?);
        try std.testing.expectEqual(.declined, end.device.?);
        try std.testing.expectEqual(0, try countKeys(&host));
        try std.testing.expectEqual(0, try countKeys(&device));
    }
}

test "after a no the device refuses the next request, a host that went away doesn't count" {
    var device: TestSide = undefined;
    try device.init("device", 0);
    defer device.deinit();
    var host: TestSide = undefined;
    try host.init("host", 0);
    defer host.deinit();
    try askSides(&device, &host);
    host.pairing.setRemote(false);
    var end = try pollUntilAnswered(&device, &host);
    try std.testing.expectEqual(.off, end.host.?);
    try std.testing.expectEqual(.lost, end.device.?);
    host.pairing.setRemote(true);

    try askSides(&device, &host);
    answerBy(&device, false);
    end = try pollUntilAnswered(&device, &host);
    try std.testing.expectEqual(.declined, end.host.?);
    host.pairing.last = null;
    var address_buf: [32]u8 = undefined;
    host.pairing.askDevice(try device.address(&address_buf));
    end = try pollUntilAnswered(&device, &host);
    try std.testing.expectEqual(.busy, end.host.?);
}

test "turning remote off on the asked side ends the request there too" {
    var device: TestSide = undefined;
    try device.init("device", 0);
    defer device.deinit();
    var host: TestSide = undefined;
    try host.init("host", 0);
    defer host.deinit();
    try askSides(&device, &host);
    device.pairing.setRemote(false);
    const end = try pollUntilAnswered(&device, &host);
    try std.testing.expectEqual(.off, end.device.?);
    try std.testing.expectEqual(.lost, end.host.?);
    try std.testing.expectEqual(null, shownBy(&device));
}

test "the port comes from TACHYTOME_PORT when it is one" {
    try std.testing.expectEqual(constants.default_port, portFrom(null));
    try std.testing.expectEqual(5000, portFrom("5000"));
    try std.testing.expectEqual(constants.default_port, portFrom("0"));
    try std.testing.expectEqual(constants.default_port, portFrom("http"));
}

test "stopping does not wait for a peer that sends nothing" {
    const io = std.testing.io;
    var device: TestSide = undefined;
    try device.init("device", 0);
    defer device.tmp.cleanup();
    defer device.guests.deinit();
    device.pairing.openWindow();
    const target: Io.net.IpAddress = .{ .ip4 = .loopback(device.pairing.listener.?.port()) };
    const stream = try target.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    try io.sleep(.fromMilliseconds(50), .awake);
    const started = Io.Clock.awake.now(io).toMilliseconds();
    device.pairing.deinit();
    try std.testing.expect(Io.Clock.awake.now(io).toMilliseconds() - started < 2000);
}
