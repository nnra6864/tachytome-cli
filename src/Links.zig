//! The host's connections: one `Link` per device in the list that is on and paired. Must not move once
//! `sync` or `unpair` started one.

const std = @import("std");
const constants = @import("constants.zig");
const Devices = @import("Devices.zig");
const keys = @import("keys.zig");
const Link = @import("Link.zig");
const log = @import("log.zig");
const pairing = @import("pairing.zig");
const Queue = @import("Queue.zig");

const Links = @This();
const Allocator = std.mem.Allocator;
const Io = std.Io;
const secureZero = std.crypto.secureZero;

shared: Link.Shared,
list: std.ArrayList(*Link) = .empty,
/// Remote is on. Off, `sync` closes every connection and no device is dialed.
remote: bool = false,

/// `keys_dir`, `own_name` and `own_id`, in hex, must outlive the links.
pub fn init(gpa: Allocator, io: Io, keys_dir: Io.Dir, own_name: []const u8, own_id: []const u8) Links {
    return .{ .shared = .{ .gpa = gpa, .io = io, .keys_dir = keys_dir, .own_name = own_name, .own_id = own_id } };
}

/// Closes every connection.
pub fn deinit(l: *Links) void {
    for (l.list.items) |link| link.destroy();
    l.list.deinit(l.shared.gpa);
    l.* = undefined;
}

/// Call when the list or the keys changed, or a job on a device ended: drops the links that are no longer
/// wanted, starts the missing ones, gives the others their addresses and updates who is paired. A device that is off keeps its link while it has
/// a job of `q`. Returns true when `devices` changed.
pub fn sync(l: *Links, devices: *Devices, q: *const Queue) bool {
    var changed = false;
    var i: usize = 0;
    while (i < l.list.items.len) {
        const link = l.list.items[i];
        if (l.remote and (link.isLeaving() or l.isWanted(link, devices, q))) {
            i += 1;
            continue;
        }
        _ = l.list.swapRemove(i);
        changed = devices.setOffline(link.name) or changed;
        link.destroy();
    }
    for (devices.config.list, devices.remotes) |entry, *remote| {
        if (std.mem.eql(u8, entry.name, constants.local_device_name)) continue;
        var psk = l.loadKey(entry.name);
        defer if (psk) |*key| secureZero(u8, key);
        changed = changed or remote.paired != (psk != null);
        remote.paired = psk != null;
        if (!l.remote or !isUsed(entry, q) or psk == null) {
            changed = devices.setOffline(entry.name) or changed;
        } else if (l.findNamed(entry.name)) |link| {
            link.setAddresses(entry.addresses) catch |e| log.warn("cannot use the new addresses of {s}: {t}", .{ entry.name, e });
        } else {
            l.start(entry, psk.?, false);
        }
    }
    return changed;
}

/// Tells the device called `name` to forget the key, call it while the key is still stored. A device in the
/// list that isn't connected is dialed once for it.
pub fn unpair(l: *Links, devices: *const Devices, name: []const u8) void {
    var psk = l.loadKey(name) orelse return;
    defer secureZero(u8, &psk);
    var connected = false;
    for (l.list.items) |link| {
        if (link.isLeaving() or !std.mem.eql(u8, link.name, name)) continue;
        link.leave();
        connected = true;
    }
    if (connected) return;
    if (devices.indexOf(name)) |index| l.start(devices.config.list[index], psk, true);
}

/// Dials a device once to have it forget `psk`, a key that isn't stored here.
pub fn disown(l: *Links, name: []const u8, address: []const u8, psk: [keys.psk_length]u8) void {
    l.start(.{ .name = name, .addresses = &.{address}, .on = true }, psk, true);
}

/// The device `name` is called `to` now, its connection stays. Call it once the key is renamed.
pub fn rename(l: *Links, name: []const u8, to: []const u8) Allocator.Error!void {
    for (l.list.items) |link| {
        if (!link.isLeaving() and std.mem.eql(u8, link.name, name)) try link.rename(to);
    }
}

/// The connection to the device `name` that isn't leaving.
pub fn findNamed(l: *const Links, name: []const u8) ?*Link {
    for (l.list.items) |link| {
        if (!link.isLeaving() and std.mem.eql(u8, link.name, name)) return link;
    }
    return null;
}

/// Call every tick: moves what the links learned into `devices` and forgets the ones that left.
/// Returns true when `devices` changed.
pub fn poll(l: *Links, devices: *Devices) bool {
    var changed = false;
    var i: usize = 0;
    while (i < l.list.items.len) {
        const link = l.list.items[i];
        const leaving = link.isLeaving();
        if (!leaving) {
            if (link.take()) |update| changed = devices.apply(l.shared.gpa, link.name, update) or changed;
        }
        if (leaving and link.isDone()) {
            _ = l.list.swapRemove(i);
            link.destroy();
            continue;
        }
        i += 1;
    }
    return changed;
}

/// True once after a device unpaired and its key was deleted here.
pub fn takeKeysChanged(l: *Links) bool {
    return l.shared.keys_changed.swap(false, .acquire);
}

fn start(l: *Links, entry: Devices.Entry, psk: [keys.psk_length]u8, leaving: bool) void {
    if (!l.remote) return;
    l.list.ensureUnusedCapacity(l.shared.gpa, 1) catch |e| return warnStart(entry.name, e);
    const link = Link.create(&l.shared, entry.name, entry.addresses, psk, leaving) catch |e| return warnStart(entry.name, e);
    l.list.appendAssumeCapacity(link);
}

fn warnStart(name: []const u8, e: anyerror) void {
    log.warn("cannot connect to device {s}: {t}", .{ name, e });
}

fn isUsed(entry: Devices.Entry, q: *const Queue) bool {
    return entry.on or q.runningOn(entry.name) != null;
}

/// Whether the list still uses this device, and its key is the one the link uses.
fn isWanted(l: *const Links, link: *const Link, devices: *const Devices, q: *const Queue) bool {
    const index = devices.indexOf(link.name) orelse return false;
    if (!isUsed(devices.config.list[index], q)) return false;
    var psk = l.loadKey(link.name) orelse return false;
    defer secureZero(u8, &psk);
    return std.mem.eql(u8, &psk, &link.psk);
}

fn loadKey(l: *const Links, name: []const u8) ?[keys.psk_length]u8 {
    // The user may call a device anything, only a name a device can have has a key.
    if (!pairing.validName(name)) return null;
    return keys.load(l.shared.io, l.shared.keys_dir, name) catch |e| {
        log.warn("cannot read the key of {s}: {t}", .{ name, e });
        return null;
    };
}

const Capabilities = @import("Capabilities.zig");
const Guests = @import("Guests.zig");
const Hub = @import("Hub.zig");
const Pairing = @import("Pairing.zig");
const Session = @import("Session.zig");

/// A daemon's networking without the daemon: both roles, driven by `step`.
const TestSide = struct {
    tmp: std.testing.TmpDir,
    guests: Guests,
    pairing: Pairing,
    links: Links,
    hub: Hub,

    fn init(side: *TestSide, name: []const u8, port: u16) !void {
        const gpa = std.testing.allocator;
        side.tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer side.tmp.cleanup();
        side.guests = try .init(gpa, std.testing.io, side.tmp.dir);
        errdefer side.guests.deinit();
        side.pairing = try Pairing.init(gpa, std.testing.io, side.tmp.dir, name, port, &side.guests);
        side.links = .init(gpa, std.testing.io, side.pairing.keys_dir, side.pairing.ownName(), name);
        side.pairing.setRemote(true);
        side.links.remote = true;
        side.hub = .init(gpa, false);
        side.hub.pairing = &side.pairing;
        side.hub.links = &side.links;
    }

    fn deinit(side: *TestSide) void {
        side.hub.deinit();
        side.links.deinit();
        side.pairing.deinit();
        side.guests.deinit();
        side.tmp.cleanup();
    }

    fn step(side: *TestSide) void {
        const devices = &side.hub.devices;
        if (side.links.takeKeysChanged()) side.pairing.refreshKeys();
        const now_ms = Io.Clock.awake.now(std.testing.io).toMilliseconds();
        if (side.pairing.poll(side.tmp.dir, now_ms)) _ = side.links.sync(devices, &side.hub.queue);
        _ = side.links.poll(devices);
    }

    /// What it tells its hosts, `busy` with a render of its own.
    fn say(side: *TestSide, busy: bool, caps: Capabilities) void {
        if (busy) std.debug.assert(side.guests.claimLocal()) else side.guests.releaseLocal();
        side.pairing.publish(caps, .{});
    }

    fn storeKey(side: *TestSide, name: []const u8, psk: [keys.psk_length]u8) !void {
        try keys.save(std.testing.io, side.pairing.keys_dir, name, psk);
        side.pairing.refreshKeys();
    }

    fn hasKey(side: *TestSide, name: []const u8) !bool {
        return try keys.load(std.testing.io, side.pairing.keys_dir, name) != null;
    }
};

const TestPair = struct {
    host: TestSide,
    device: TestSide,

    const psk: [keys.psk_length]u8 = @splat(5);

    /// Both hold the same key and the host lists the device.
    fn init(pair: *TestPair) !void {
        try pair.device.init("device", 0);
        errdefer pair.device.deinit();
        try pair.device.storeKey("host", psk);
        pair.device.step();
        pair.device.say(true, .{ .ffmpeg = "8.0", .encoders = &.{"libx264"} });
        try pair.host.init("host", 0);
        errdefer pair.host.deinit();
        try pair.host.storeKey("device", psk);
        var buffer: [32]u8 = undefined;
        const address = try std.fmt.bufPrint(&buffer, "127.0.0.1:{d}", .{pair.device.pairing.listener.?.port()});
        _ = try pair.host.hub.devices.set(std.testing.allocator, .{ .list = &.{.{ .name = "device", .addresses = &.{address}, .on = true }} });
    }

    fn deinit(pair: *TestPair) void {
        pair.host.deinit();
        pair.device.deinit();
    }

    fn remote(pair: *TestPair) *Devices.Remote {
        return &pair.host.hub.devices.remotes[0];
    }

    fn stepUntil(pair: *TestPair, state: Devices.RemoteState) !void {
        for (0..2000) |_| {
            pair.device.step();
            pair.host.step();
            if (pair.remote().state == state) return;
            try std.testing.io.sleep(.fromMilliseconds(5), .awake);
        }
        std.debug.print("still {t}, wanted {t}\n", .{ pair.remote().state, state });
        return error.TestTimeout;
    }

    fn stepUntilNoKeys(pair: *TestPair) !void {
        for (0..2000) |_| {
            pair.device.step();
            pair.host.step();
            if (!try pair.host.hasKey("device") and !try pair.device.hasKey("host")) return;
            try std.testing.io.sleep(.fromMilliseconds(5), .awake);
        }
        return error.TestTimeout;
    }
};

test "a device's status reaches the host, and changes follow" {
    var pair: TestPair = undefined;
    try pair.init();
    defer pair.deinit();
    try pair.stepUntil(.busy);
    try std.testing.expect(pair.remote().paired);
    try std.testing.expectEqualStrings("8.0", pair.remote().caps.ffmpeg.?);
    try std.testing.expect(pair.remote().last_seen != null);
    pair.device.say(false, .{ .ffmpeg = "9.0" });
    try pair.stepUntil(.idle);
    try std.testing.expectEqualStrings("9.0", pair.remote().caps.ffmpeg.?);
    try std.testing.expect(pair.remote().rtt_ms != null);
    pair.device.guests.setPause(.on);
    try pair.stepUntil(.paused);
    pair.device.guests.setPause(.off);
    try pair.stepUntil(.idle);
}

test "turning remote off closes every connection, on dials again" {
    var pair: TestPair = undefined;
    try pair.init();
    defer pair.deinit();
    try pair.stepUntil(.busy);
    const host = &pair.host;
    host.hub.queue = try Queue.parse(std.testing.allocator,
        \\{"version":1,"jobs":[{"id":"a","owner":1,"args":[],"input":{"path":"p"},"temp":"t","state":"rendering","running_on":"device"}]}
    );
    host.hub.setRemote(false);
    try std.testing.expect(host.links.sync(&host.hub.devices, &host.hub.queue));
    try std.testing.expectEqual(0, host.links.list.items.len);
    try std.testing.expectEqual(.offline, pair.remote().state);
    try std.testing.expect(pair.remote().paired);
    host.links.unpair(&host.hub.devices, "device");
    try std.testing.expectEqual(0, host.links.list.items.len);

    host.hub.setRemote(true);
    _ = host.links.sync(&host.hub.devices, &host.hub.queue);
    try pair.stepUntil(.busy);
}

test "turning a device off closes its connection" {
    const gpa = std.testing.allocator;
    var pair: TestPair = undefined;
    try pair.init();
    defer pair.deinit();
    try pair.stepUntil(.busy);
    var entry = pair.host.hub.devices.config.list[0];
    entry.on = false;
    _ = try pair.host.hub.devices.set(gpa, .{ .list = &.{entry} });
    try std.testing.expect(pair.host.links.sync(&pair.host.hub.devices, &pair.host.hub.queue));
    try std.testing.expectEqual(0, pair.host.links.list.items.len);
    try std.testing.expectEqual(.offline, pair.remote().state);
    try std.testing.expect(pair.remote().paired);
}

test "a device turned off keeps its connection while it has a job" {
    const gpa = std.testing.allocator;
    var pair: TestPair = undefined;
    try pair.init();
    defer pair.deinit();
    try pair.stepUntil(.busy);
    const host = &pair.host;
    host.hub.queue = try Queue.parse(gpa,
        \\{"version":1,"jobs":[{"id":"a","owner":1,"args":[],"input":{"path":"p"},"temp":"t","state":"rendering","running_on":"device"}]}
    );
    var entry = host.hub.devices.config.list[0];
    entry.on = false;
    _ = try host.hub.devices.set(gpa, .{ .list = &.{entry} });
    _ = host.links.sync(&host.hub.devices, &host.hub.queue);
    try std.testing.expectEqual(1, host.links.list.items.len);
    host.hub.queue.jobs.items[0].state = .done;
    _ = host.links.sync(&host.hub.devices, &host.hub.queue);
    try std.testing.expectEqual(0, host.links.list.items.len);
}

test "unpairing on the host deletes the device's key too" {
    var pair: TestPair = undefined;
    try pair.init();
    defer pair.deinit();
    try pair.stepUntil(.busy);
    pair.host.links.unpair(&pair.host.hub.devices, "device");
    pair.host.pairing.unpair("device");
    try pair.stepUntilNoKeys();
    pair.host.step();
    try std.testing.expect(!pair.remote().paired);
}

test "unpairing a device that is off dials it once to tell it" {
    const gpa = std.testing.allocator;
    var pair: TestPair = undefined;
    try pair.init();
    defer pair.deinit();
    var entry = pair.host.hub.devices.config.list[0];
    entry.on = false;
    _ = try pair.host.hub.devices.set(gpa, .{ .list = &.{entry} });
    pair.host.links.unpair(&pair.host.hub.devices, "device");
    pair.host.pairing.unpair("device");
    try pair.stepUntilNoKeys();
    for (0..2000) |_| {
        if (pair.host.links.list.items.len == 0) break;
        pair.host.step();
        try std.testing.io.sleep(.fromMilliseconds(5), .awake);
    } else return error.TestTimeout;
}

test "unpairing on the device deletes the host's key too" {
    var pair: TestPair = undefined;
    try pair.init();
    defer pair.deinit();
    try pair.stepUntil(.busy);
    pair.device.pairing.unpair("host");
    try pair.stepUntilNoKeys();
    for (0..2000) |_| {
        pair.device.step();
        pair.host.step();
        if (!pair.remote().paired) break;
        try std.testing.io.sleep(.fromMilliseconds(5), .awake);
    } else return error.TestTimeout;
    try std.testing.expectEqual(0, pair.host.links.list.items.len);
}

test "a device that lost the key is unpaired, and the host keeps its key" {
    var pair: TestPair = undefined;
    try pair.init();
    defer pair.deinit();
    _ = try keys.remove(std.testing.io, pair.device.pairing.keys_dir, "host");
    try pair.stepUntil(.unpaired);
    try std.testing.expect(try pair.host.hasKey("device"));
}

test "renaming a device keeps its connection, its state and its job" {
    const gpa = std.testing.allocator;
    var pair: TestPair = undefined;
    try pair.init();
    defer pair.deinit();
    try pair.stepUntil(.busy);
    const host = &pair.host;
    host.hub.queue = try Queue.parse(gpa,
        \\{"version":1,"jobs":[
        \\{"id":"a","owner":1,"args":[],"input":{"path":"p"},"temp":"t","state":"rendering","running_on":"device"},
        \\{"id":"b","owner":1,"args":[],"input":{"path":"p"},"temp":"t","state":"waiting","device":"device"}]}
    );
    const link = host.links.list.items[0];
    try host.hub.handleText("{\"type\":\"rename\",\"version\":1,\"client\":1,\"name\":\"device\",\"to\":\"phone\"}");
    try std.testing.expect(host.hub.queue_dirty and host.hub.devices_dirty);
    try std.testing.expect(!try host.hasKey("device") and try host.hasKey("phone"));
    try std.testing.expectEqualStrings("phone", host.hub.devices.config.list[0].name);
    try std.testing.expect(host.hub.queue.jobs.items[0].isOn("phone"));
    try std.testing.expectEqualStrings("phone", host.hub.queue.jobs.items[1].device.?);

    // Only the same connection can bring this.
    pair.device.say(false, .{ .ffmpeg = "9.0" });
    try pair.stepUntil(.idle);
    try std.testing.expectEqual(1, host.links.list.items.len);
    try std.testing.expectEqual(link, host.links.findNamed("phone").?);
    try std.testing.expect(link.isConnected() and pair.remote().paired);

    try host.hub.handleText("{\"type\":\"rename\",\"version\":1,\"client\":1,\"name\":\"phone\",\"to\":\"\"}");
    try std.testing.expect(try host.hasKey("device") and !try host.hasKey("phone"));
    try std.testing.expectEqualStrings("device", host.hub.devices.config.list[0].name);
    try std.testing.expect(host.hub.queue.jobs.items[0].isOn("device"));
    try std.testing.expect(link.isConnected());
}

test "a device that renames its host ends the connection, and the host comes back under the new name" {
    var pair: TestPair = undefined;
    try pair.init();
    defer pair.deinit();
    try pair.stepUntil(.busy);
    try pair.device.hub.handleText("{\"type\":\"rename\",\"version\":1,\"client\":1,\"name\":\"host\",\"to\":\"desktop\"}");
    try std.testing.expect(!try pair.device.hasKey("host") and try pair.device.hasKey("desktop"));
    try pair.stepUntil(.offline);
    try pair.stepUntil(.busy);
    try std.testing.expect(try pair.host.hasKey("device"));
    pair.device.pairing.unpair("desktop");
    try pair.stepUntilNoKeys();
}

test "a new key replaces the connection" {
    var pair: TestPair = undefined;
    try pair.init();
    defer pair.deinit();
    try pair.stepUntil(.busy);
    const old = pair.host.links.list.items[0].psk;
    try pair.device.storeKey("host", @splat(8));
    try pair.host.storeKey("device", @splat(8));
    pair.host.step();
    try std.testing.expectEqual(1, pair.host.links.list.items.len);
    try std.testing.expect(!std.mem.eql(u8, &old, &pair.host.links.list.items[0].psk));
    try pair.stepUntil(.busy);
}

/// Gives the device other addresses, like a `devices` request.
fn setAddresses(pair: *TestPair, addresses: []const []const u8) !void {
    const hub = &pair.host.hub;
    _ = try hub.devices.set(std.testing.allocator, .{ .list = &.{.{ .name = "device", .addresses = addresses, .on = true }} });
    _ = pair.host.links.sync(&hub.devices, &hub.queue);
}

test "the first address where the right device answers is used, others are passed over" {
    const io = std.testing.io;
    var pair: TestPair = undefined;
    try pair.init();
    defer pair.deinit();
    // Another install that has a key, just not this one.
    var stranger: TestSide = undefined;
    try stranger.init("stranger", 0);
    defer stranger.deinit();
    try stranger.storeKey("someone", @splat(6));
    stranger.step();
    // Something that accepts and says nothing.
    const any_port: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var silent = try any_port.listen(io, .{});
    defer silent.deinit(io);
    var buffers: [3][32]u8 = undefined;
    const real = try std.fmt.bufPrint(&buffers[0], "127.0.0.1:{d}", .{pair.device.pairing.listener.?.port()});
    const wrong = try std.fmt.bufPrint(&buffers[1], "127.0.0.1:{d}", .{stranger.pairing.listener.?.port()});
    const mute = try std.fmt.bufPrint(&buffers[2], "127.0.0.1:{d}", .{silent.socket.address.getPort()});
    try setAddresses(&pair, &.{ "127.0.0.1:1", wrong, mute, real });
    try pair.stepUntil(.busy);
    try std.testing.expectEqualStrings(real, pair.remote().address.?);

    try setAddresses(&pair, &.{ "127.0.0.1:1", wrong });
    try pair.stepUntil(.unpaired);
}

test "new addresses keep the connection when it uses one of them, otherwise the same link dials again" {
    var pair: TestPair = undefined;
    try pair.init();
    defer pair.deinit();
    try pair.stepUntil(.busy);
    const link = pair.host.links.list.items[0];
    var buffers: [2][32]u8 = undefined;
    const port = pair.device.pairing.listener.?.port();
    const by_ip = try std.fmt.bufPrint(&buffers[0], "127.0.0.1:{d}", .{port});
    const by_name = try std.fmt.bufPrint(&buffers[1], "localhost:{d}", .{port});

    try setAddresses(&pair, &.{ by_name, by_ip });
    pair.device.say(false, .{ .ffmpeg = "9.0" });
    try pair.stepUntil(.idle);
    try std.testing.expectEqualStrings(by_ip, pair.remote().address.?);

    try setAddresses(&pair, &.{by_name});
    for (0..2000) |_| {
        pair.device.step();
        pair.host.step();
        if (std.mem.eql(u8, by_name, pair.remote().address.?)) break;
        try std.testing.io.sleep(.fromMilliseconds(5), .awake);
    } else return error.TestTimeout;
    try std.testing.expectEqual(1, pair.host.links.list.items.len);
    try std.testing.expectEqual(link, pair.host.links.list.items[0]);

    // Nowhere to dial is offline, and a new address is dialed right away.
    try setAddresses(&pair, &.{});
    try pair.stepUntil(.offline);
    try setAddresses(&pair, &.{by_ip});
    try pair.stepUntil(.idle);
}

test "a handshake alone, which can be a recording, doesn't end the connection of the host" {
    const io = std.testing.io;
    var pair: TestPair = undefined;
    try pair.init();
    defer pair.deinit();
    try pair.stepUntil(.busy);

    const target: Io.net.IpAddress = .{ .ip4 = .loopback(pair.device.pairing.listener.?.port()) };
    const stream = try target.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var buffers: [2][4096]u8 = undefined;
    var reader = stream.reader(io, &buffers[0]);
    var writer = stream.writer(io, &buffers[1]);
    var session = try Session.dial(std.testing.allocator, io, &reader.interface, &writer.interface, "host", TestPair.psk);
    defer session.deinit();
    for (0..100) |_| {
        pair.device.step();
        pair.host.step();
        try std.testing.expectEqual(.busy, pair.remote().state);
        try io.sleep(.fromMilliseconds(5), .awake);
    }
}

test "a name no device can have is unpaired, not an error" {
    var side: TestSide = undefined;
    try side.init("host", 0);
    defer side.deinit();
    _ = try side.hub.devices.set(std.testing.allocator, .{ .list = &.{.{ .name = "my phone/../x", .addresses = &.{"a"}, .on = true }} });
    try std.testing.expect(!side.links.sync(&side.hub.devices, &side.hub.queue));
    try std.testing.expect(!side.hub.devices.remotes[0].paired);
}
