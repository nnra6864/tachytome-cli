//! The device list from Tachytome's config, and `devices.json`, the file that shows it.

const std = @import("std");
const Capabilities = @import("Capabilities.zig");
const constants = @import("constants.zig");
const device_status = @import("device_status.zig");
const Queue = @import("Queue.zig");
const test_util = @import("test_util.zig");
const own_version = @import("version.zig");

const Devices = @This();
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const Stringify = std.json.Stringify;

/// What to do with a device that is on but cannot be reached.
pub const OnUnreachable = enum { next, stop };

/// One line of the list.
pub const Entry = struct {
    name: []const u8,
    /// Where to look for it, in this order. `local` has none.
    addresses: []const []const u8,
    on: bool,
};

/// How a paired device that is on is doing.
pub const RemoteState = enum { offline, idle, busy, paused, unpaired };

/// What is known about one device in the list besides `local`, where it is all defaults.
pub const Remote = struct {
    /// A key is stored here.
    paired: bool = false,
    /// `unpaired` is a device that no longer has the key.
    state: RemoteState = .offline,
    /// Kept while the device is offline or off.
    caps: Capabilities = .{},
    /// The one it was last connected at, shown while it is connected.
    address: ?[]u8 = null,
    rtt_ms: ?u32 = null,
    last_seen: ?i64 = null,
    /// How many jobs of this machine it takes at once.
    slots: u32 = 1,
    /// Kept like `caps`.
    profile: device_status.Profile = .{},
    /// The last dial failed, so jobs skip it.
    is_unreachable: bool = false,
    /// Why, when the two versions don't speak the same protocol.
    version_issue: ?VersionIssue = null,
    /// The queue was paused for that already, see `OnUnreachable.stop`.
    paused_queue: bool = false,

    fn deinit(remote: *Remote, gpa: Allocator) void {
        remote.caps.deinit(gpa);
        remote.profile.deinit(gpa);
        if (remote.address) |address| gpa.free(address);
    }
};

/// Which side of a connection has to be updated before they can talk.
pub const VersionIssue = enum { too_old, too_new };

/// What a connection learned about its device. Null `caps`, `profile`, `address` and `last_seen` leave the known ones alone.
pub const Update = struct {
    state: RemoteState = .offline,
    caps: ?Capabilities = null,
    address: ?[]u8 = null,
    rtt_ms: ?u32 = null,
    last_seen: ?i64 = null,
    slots: u32 = 1,
    profile: ?device_status.Profile = null,
    is_unreachable: bool = false,
    /// Why, when the two versions don't speak the same protocol.
    version_issue: ?VersionIssue = null,

    /// Frees what `apply` would take over.
    pub fn deinit(update: *Update, gpa: Allocator) void {
        if (update.caps) |*caps| caps.deinit(gpa);
        if (update.profile) |*profile| profile.deinit(gpa);
        if (update.address) |address| gpa.free(address);
    }
};

/// What a `devices` request carries.
pub const Config = struct {
    list: []const Entry = &.{},
    grace_s: u32 = constants.default_grace_s,
    on_unreachable: OnUnreachable = .next,

    /// True when both hold the same list and options.
    pub fn eql(a: Config, b: Config) bool {
        if (a.grace_s != b.grace_s or a.on_unreachable != b.on_unreachable or a.list.len != b.list.len) return false;
        for (a.list, b.list) |x, y| {
            if (x.on != y.on or !std.mem.eql(u8, x.name, y.name) or !sameAddresses(x.addresses, y.addresses)) return false;
        }
        return true;
    }
};

/// Whether both have the same addresses in the same order.
pub fn sameAddresses(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!std.mem.eql(u8, x, y)) return false;
    return true;
}

config: Config = .{},
memory: ArenaAllocator.State = .init,
/// One per entry of `config.list`.
remotes: []Remote = &.{},
local: Capabilities = .{},
/// Whether `local` was probed from the `ffmpeg` in `PATH`, the one hosts get.
local_is_default: bool = true,
/// What the `ffmpeg` in `PATH` can do while `local` is another program.
default_caps: Capabilities = .{},
/// From before the restart, until there is a list, see `recall`.
earlier: ?std.json.Parsed(Saved) = null,

/// Frees the stored list.
pub fn deinit(d: *Devices, gpa: Allocator) void {
    d.memory.promote(gpa).deinit();
    for (d.remotes) |*remote| remote.deinit(gpa);
    gpa.free(d.remotes);
    d.local.deinit(gpa);
    d.default_caps.deinit(gpa);
    if (d.earlier) |earlier| earlier.deinit();
    d.* = undefined;
}

/// Stores what ffmpeg on this machine can do and takes over `caps`. Returns false when it is what is stored already.
pub fn setLocal(d: *Devices, gpa: Allocator, caps: Capabilities) bool {
    return replaceCaps(gpa, &d.local, caps);
}

/// Like `setLocal`, for the `ffmpeg` in `PATH` when `local` is another program.
pub fn setDefaultCaps(d: *Devices, gpa: Allocator, caps: Capabilities) bool {
    return replaceCaps(gpa, &d.default_caps, caps);
}

/// What this machine offers to hosts.
pub fn offered(d: *const Devices) Capabilities {
    return if (d.local_is_default) d.local else d.default_caps;
}

/// Index of the entry with this name.
pub fn indexOf(d: *const Devices, name: []const u8) ?usize {
    return indexIn(d.config.list, name);
}

fn indexIn(list: []const Entry, name: []const u8) ?usize {
    for (list, 0..) |entry, i| {
        if (std.mem.eql(u8, entry.name, name)) return i;
    }
    return null;
}

/// Whether the list has a device called `name`.
pub fn has(d: *const Devices, name: []const u8) bool {
    return d.indexOf(name) != null;
}

/// Calls the device `name` `to`, it keeps what is known about it. False when it isn't in the list.
pub fn rename(d: *Devices, gpa: Allocator, name: []const u8, to: []const u8) Allocator.Error!bool {
    const index = d.indexOf(name) orelse return false;
    var arena = d.memory.promote(gpa);
    defer d.memory = arena.state;
    const copy = try arena.allocator().dupe(u8, to);
    const list = try arena.allocator().dupe(Entry, d.config.list);
    list[index].name = copy;
    d.config.list = list;
    return true;
}

/// Stores what a connection learned and takes over its `caps`, `profile` and `address`. Returns true when the device is in the list.
pub fn apply(d: *Devices, gpa: Allocator, name: []const u8, update: Update) bool {
    const index = d.indexOf(name) orelse {
        var unused = update;
        unused.deinit(gpa);
        return false;
    };
    const remote = &d.remotes[index];
    remote.state = update.state;
    remote.rtt_ms = update.rtt_ms;
    remote.slots = update.slots;
    remote.is_unreachable = update.is_unreachable;
    remote.version_issue = update.version_issue;
    if (isConnected(update.state)) remote.paused_queue = false;
    if (update.last_seen) |at| remote.last_seen = at;
    if (update.caps) |caps| _ = replaceCaps(gpa, &remote.caps, caps);
    if (update.profile) |profile| {
        remote.profile.deinit(gpa);
        remote.profile = profile;
    }
    if (update.address) |address| {
        if (remote.address) |old| gpa.free(old);
        remote.address = address;
    }
    return true;
}

fn isConnected(state: RemoteState) bool {
    return switch (state) {
        .idle, .busy, .paused => true,
        .offline, .unpaired => false,
    };
}

/// Marks a device whose connection was closed from here. Returns true when that changed something.
pub fn setOffline(d: *Devices, name: []const u8) bool {
    const index = d.indexOf(name) orelse return false;
    const remote = &d.remotes[index];
    remote.paused_queue = false;
    if (remote.state == .offline and remote.rtt_ms == null and !remote.is_unreachable) return false;
    remote.is_unreachable = false;
    remote.version_issue = null;
    remote.state = .offline;
    remote.rtt_ms = null;
    return true;
}

fn replaceCaps(gpa: Allocator, current: *Capabilities, caps: Capabilities) bool {
    var next = caps;
    if (current.eql(next)) {
        next.deinit(gpa);
        return false;
    }
    current.deinit(gpa);
    current.* = next;
    return true;
}

/// Stores a copy of `next`, a device that keeps its name keeps what is known about it. Of several with the same
/// name only the first counts.
/// Returns false when it is what is stored already.
pub fn set(d: *Devices, gpa: Allocator, next: Config) Allocator.Error!bool {
    var arena = ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    var entries: std.ArrayList(Entry) = try .initCapacity(a, next.list.len);
    for (next.list) |src| {
        if (indexIn(entries.items, src.name) != null) continue;
        const addresses = try a.alloc([]const u8, src.addresses.len);
        for (src.addresses, addresses) |from, *to| to.* = try a.dupe(u8, from);
        entries.appendAssumeCapacity(.{ .name = try a.dupe(u8, src.name), .addresses = addresses, .on = src.on });
    }
    const list = entries.items;
    const config: Config = .{ .list = list, .grace_s = next.grace_s, .on_unreachable = next.on_unreachable };
    if (d.config.eql(config)) {
        arena.deinit();
        return false;
    }
    const remotes = try gpa.alloc(Remote, list.len);
    for (list, remotes) |entry, *remote| {
        remote.* = .{};
        const old = d.indexOf(entry.name) orelse continue;
        std.mem.swap(Remote, remote, &d.remotes[old]);
    }
    for (d.remotes) |*remote| remote.deinit(gpa);
    gpa.free(d.remotes);
    d.remotes = remotes;
    d.memory.promote(gpa).deinit();
    d.memory = arena.state;
    d.config = config;
    if (list.len > 0) try d.useEarlier(gpa);
    return true;
}

/// The part of a `devices.json` that outlives the daemon.
const Saved = struct {
    devices: []const struct {
        name: []const u8,
        ffmpeg: ?[]const u8 = null,
        encoders: []const []const u8 = &.{},
        features: []const []const u8 = &.{},
    } = &.{},
};

/// Takes what the devices could do from `text`, a `devices.json` of an earlier daemon. The first list gets it, for
/// devices that didn't connect yet. `local` is left out, it is probed anyway.
pub fn recall(d: *Devices, gpa: Allocator, text: []const u8) !void {
    const earlier = try std.json.parseFromSlice(Saved, gpa, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    if (d.earlier) |old| old.deinit();
    d.earlier = earlier;
}

fn useEarlier(d: *Devices, gpa: Allocator) Allocator.Error!void {
    const earlier = d.earlier orelse return;
    d.earlier = null;
    defer earlier.deinit();
    for (earlier.value.devices) |saved| {
        if (saved.ffmpeg == null or std.mem.eql(u8, saved.name, constants.local_device_name)) continue;
        const remote = &d.remotes[d.indexOf(saved.name) orelse continue];
        if (remote.caps.ffmpeg != null) continue;
        const known: Capabilities = .{ .ffmpeg = saved.ffmpeg, .encoders = saved.encoders, .features = saved.features };
        _ = replaceCaps(gpa, &remote.caps, try known.clone(gpa));
    }
}

/// What `local` does besides the jobs of the queue.
pub const Here = struct {
    /// It renders for a host.
    has_guest: bool = false,
    is_paused: bool = false,
};

/// The JSON of `devices.json`, caller frees. A device shows the job it has in `q`, and `local` is `busy` while
/// it has one too.
pub fn render(d: *const Devices, gpa: Allocator, q: *const Queue, here: Here) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    var jw: Stringify = .{ .writer = &aw.writer };
    try jw.beginObject();
    try jw.objectField("version");
    try jw.write(constants.devices_version);
    try jw.objectField("devices");
    try jw.beginArray();
    for (d.config.list, d.remotes) |entry, remote| {
        const job = if (q.ownOn(entry.name)) |index| q.jobs.items[index].id else null;
        try writeEntry(&jw, entry, remote, d.local, job, here);
    }
    try jw.endArray();
    try jw.endObject();
    try aw.writer.writeByte('\n');
    return aw.toOwnedSlice();
}

fn writeEntry(jw: *Stringify, entry: Entry, remote: Remote, local: Capabilities, job: ?[]const u8, here: Here) !void {
    const is_local = std.mem.eql(u8, entry.name, constants.local_device_name);
    const local_state: []const u8 = if (here.is_paused) "paused" else if (job != null or here.has_guest) "busy" else "idle";
    // A farm with one of our jobs may still have room for more.
    const known_state: RemoteState = if (remote.state == .idle and job != null) .busy else remote.state;
    const remote_state: []const u8 = if (remote.paired) @tagName(known_state) else "unpaired";
    const state: []const u8 = if (!entry.on) "off" else if (is_local) local_state else remote_state;
    const is_away = entry.on and remote.paired and remote.is_unreachable;
    const warning: ?[]const u8 = if (!is_away) null else if (remote.version_issue) |issue| @tagName(issue) else constants.unreachable_error;
    const version: ?[]const u8 = if (is_local) own_version.current else if (remote.profile.version.len > 0) remote.profile.version else null;
    const caps = if (is_local) local else remote.caps;
    const is_connected = remote.paired and isConnected(remote.state);
    try jw.beginObject();
    try jw.objectField("name");
    try jw.write(entry.name);
    try jw.objectField("addresses");
    try jw.write(entry.addresses);
    try jw.objectField("address");
    try jw.write(if (is_connected) remote.address else null);
    try jw.objectField("paired");
    try jw.write(remote.paired);
    try jw.objectField("state");
    try jw.write(state);
    try jw.objectField("job");
    try jw.write(job);
    try jw.objectField("ffmpeg");
    try jw.write(caps.ffmpeg);
    try jw.objectField("encoders");
    try jw.write(caps.encoders);
    try jw.objectField("features");
    try jw.write(caps.features);
    try jw.objectField("rtt_ms");
    try jw.write(remote.rtt_ms);
    try jw.objectField("last_seen");
    try jw.write(remote.last_seen);
    try jw.objectField("version");
    try jw.write(version);
    try jw.objectField("warning");
    try jw.write(warning);
    try jw.endObject();
}

test "an empty list renders an empty file" {
    const gpa = std.testing.allocator;
    var d: Devices = .{};
    defer d.deinit(gpa);
    const text = try d.render(gpa, &.{}, .{});
    defer gpa.free(text);
    try std.testing.expectEqualStrings("{\"version\":1,\"devices\":[]}\n", text);
}

test "local is idle, the others unpaired, and a device that is off says off" {
    const gpa = std.testing.allocator;
    var d: Devices = .{};
    defer d.deinit(gpa);
    const list = [_]Entry{
        .{ .name = "local", .addresses = &.{}, .on = true },
        .{ .name = "phone", .addresses = &.{"192.168.1.5"}, .on = true },
        .{ .name = "nas", .addresses = &.{ "nas:5000", "100.64.0.9" }, .on = false },
    };
    _ = try d.set(gpa, .{ .list = &list });
    const text = try d.render(gpa, &.{}, .{});
    defer gpa.free(text);
    const start = ",\"job\":null,\"ffmpeg\":null,\"encoders\":[],\"features\":[],\"rtt_ms\":null,\"last_seen\":null,\"version\":";
    const tail = start ++ "null,\"warning\":null}";
    const expected = "{\"version\":1,\"devices\":[" ++
        "{\"name\":\"local\",\"addresses\":[],\"address\":null,\"paired\":false,\"state\":\"idle\"" ++ start ++ "\"" ++ own_version.current ++ "\",\"warning\":null}," ++
        "{\"name\":\"phone\",\"addresses\":[\"192.168.1.5\"],\"address\":null,\"paired\":false,\"state\":\"unpaired\"" ++ tail ++ "," ++
        "{\"name\":\"nas\",\"addresses\":[\"nas:5000\",\"100.64.0.9\"],\"address\":null,\"paired\":false,\"state\":\"off\"" ++ tail ++ "]}\n";
    try std.testing.expectEqualStrings(expected, text);
}

test "a device that is offline after a restart can still do what it could before" {
    const gpa = std.testing.allocator;
    const list = [_]Entry{
        .{ .name = "local", .addresses = &.{}, .on = true },
        .{ .name = "phone", .addresses = &.{"a"}, .on = true },
        .{ .name = "nas", .addresses = &.{"b"}, .on = false },
    };
    var before: Devices = .{};
    defer before.deinit(gpa);
    _ = try before.set(gpa, .{ .list = &list });
    _ = before.setLocal(gpa, try localCaps(gpa, two_encoders));
    _ = before.apply(gpa, "phone", .{ .state = .idle, .caps = try localCaps(gpa, two_encoders) });
    const text = try before.render(gpa, &.{}, .{});
    defer gpa.free(text);

    var d: Devices = .{};
    defer d.deinit(gpa);
    try d.recall(gpa, text);
    _ = try d.set(gpa, .{ .grace_s = 5 });
    _ = try d.set(gpa, .{ .list = &list });
    try std.testing.expect(d.remotes[1].caps.eql(before.remotes[1].caps));
    try std.testing.expectEqual(RemoteState.offline, d.remotes[1].state);
    try std.testing.expectEqual(@as(?[]const u8, null), d.remotes[2].caps.ffmpeg);
    try std.testing.expectEqual(@as(?[]const u8, null), d.local.ffmpeg);
    try std.testing.expect(std.meta.isError(d.recall(gpa, "{\"devices\":")));
}

test "set stores a copy, replaces the old list and reports whether it changed" {
    const gpa = std.testing.allocator;
    var d: Devices = .{};
    defer d.deinit(gpa);
    var name = "phone".*;
    const first = [_]Entry{.{ .name = &name, .addresses = &.{"a"}, .on = true }};
    try std.testing.expect(try d.set(gpa, .{ .list = &first, .grace_s = 30, .on_unreachable = .stop }));
    name[0] = 'X';
    try std.testing.expectEqualStrings("phone", d.config.list[0].name);
    try std.testing.expectEqual(@as(u32, 30), d.config.grace_s);
    try std.testing.expectEqual(OnUnreachable.stop, d.config.on_unreachable);
    try std.testing.expect(!try d.set(gpa, d.config));
    const same = [_]Entry{.{ .name = "phone", .addresses = &.{"a"}, .on = true }};
    try std.testing.expect(!try d.set(gpa, .{ .list = &same, .grace_s = 30, .on_unreachable = .stop }));
    const off = [_]Entry{.{ .name = "phone", .addresses = &.{"a"}, .on = false }};
    try std.testing.expect(try d.set(gpa, .{ .list = &off, .grace_s = 30, .on_unreachable = .stop }));
    try std.testing.expect(try d.set(gpa, .{ .list = &off, .grace_s = 31, .on_unreachable = .stop }));
}

fn localCaps(gpa: Allocator, encoders: []const u8) !Capabilities {
    return Capabilities.build(gpa, .{
        .version = "ffmpeg version 7.1.1 Copyright\n",
        .encoders = encoders,
        .bsfs = "Bitstream filters:\nsetts\n",
    }, test_util.AllowHardware{});
}

const two_encoders = "Encoders:\n ------\n V....D libx264  x\n A....D aac  y\n";

test "local shows its capabilities and the other devices stay empty" {
    const gpa = std.testing.allocator;
    var d: Devices = .{};
    defer d.deinit(gpa);
    const list = [_]Entry{
        .{ .name = "local", .addresses = &.{}, .on = true },
        .{ .name = "phone", .addresses = &.{"a"}, .on = true },
    };
    _ = try d.set(gpa, .{ .list = &list });
    try std.testing.expect(d.setLocal(gpa, try localCaps(gpa, two_encoders)));
    const text = try d.render(gpa, &.{}, .{});
    defer gpa.free(text);
    const expected = "{\"version\":1,\"devices\":[" ++
        "{\"name\":\"local\",\"addresses\":[],\"address\":null,\"paired\":false,\"state\":\"idle\",\"job\":null," ++
        "\"ffmpeg\":\"7.1.1\",\"encoders\":[\"libx264\",\"aac\"],\"features\":[\"setts\"],\"rtt_ms\":null,\"last_seen\":null,\"version\":\"" ++ own_version.current ++ "\",\"warning\":null}," ++
        "{\"name\":\"phone\",\"addresses\":[\"a\"],\"address\":null,\"paired\":false,\"state\":\"unpaired\",\"job\":null," ++
        "\"ffmpeg\":null,\"encoders\":[],\"features\":[],\"rtt_ms\":null,\"last_seen\":null,\"version\":null,\"warning\":null}]}\n";
    try std.testing.expectEqualStrings(expected, text);
}

test "setLocal reports a change once and a failed probe empties it again" {
    const gpa = std.testing.allocator;
    var d: Devices = .{};
    defer d.deinit(gpa);
    try std.testing.expect(!d.setLocal(gpa, .{}));
    try std.testing.expect(d.setLocal(gpa, try localCaps(gpa, two_encoders)));
    try std.testing.expect(!d.setLocal(gpa, try localCaps(gpa, two_encoders)));
    try std.testing.expect(d.setLocal(gpa, try localCaps(gpa, "Encoders:\n ------\n V....D libx264  x\n")));
    try std.testing.expect(d.setLocal(gpa, .{}));
    try std.testing.expectEqual(@as(?[]const u8, null), d.local.ffmpeg);
}

test "a device shows the job it has, and local is busy with one of a host too" {
    const gpa = std.testing.allocator;
    var d: Devices = .{};
    defer d.deinit(gpa);
    const list = [_]Entry{
        .{ .name = "local", .addresses = &.{}, .on = true },
        .{ .name = "phone", .addresses = &.{"a"}, .on = true },
    };
    _ = try d.set(gpa, .{ .list = &list });
    var q = try Queue.parse(gpa,
        \\{"version":1,"jobs":[
        \\{"id":"j2","owner":1,"args":[],"input":{"path":"p"},"temp":"t","state":"downloading","running_on":"phone"},
        \\{"id":"j1","owner":1,"args":[],"input":{"path":"p"},"temp":"t","state":"rendering","running_on":"local"}]}
    );
    defer q.deinit(gpa);
    const guest = try d.render(gpa, &.{}, .{ .has_guest = true });
    defer gpa.free(guest);
    try std.testing.expect(std.mem.indexOf(u8, guest, "\"name\":\"local\",\"addresses\":[],\"address\":null,\"paired\":false,\"state\":\"busy\",\"job\":null") != null);
    const text = try d.render(gpa, &q, .{});
    defer gpa.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"name\":\"local\",\"addresses\":[],\"address\":null,\"paired\":false,\"state\":\"busy\",\"job\":\"j1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"state\":\"unpaired\",\"job\":\"j2\"") != null);
    const paused = try d.render(gpa, &q, .{ .is_paused = true });
    defer gpa.free(paused);
    try std.testing.expect(std.mem.indexOf(u8, paused, "\"state\":\"paused\",\"job\":\"j1\"") != null);
}

test "what a connection learned shows, and survives turning the device off, moving it and new addresses" {
    const gpa = std.testing.allocator;
    var d: Devices = .{};
    defer d.deinit(gpa);
    const phone: Entry = .{ .name = "phone", .addresses = &.{"a"}, .on = true };
    const nas: Entry = .{ .name = "nas", .addresses = &.{"b"}, .on = true };
    _ = try d.set(gpa, .{ .list = &.{ phone, nas } });
    d.remotes[0].paired = true;
    try std.testing.expect(d.apply(gpa, "phone", .{ .state = .busy, .caps = try localCaps(gpa, two_encoders), .address = try gpa.dupe(u8, "a"), .rtt_ms = 3, .last_seen = 100 }));
    const connected = try d.render(gpa, &.{}, .{});
    defer gpa.free(connected);
    try std.testing.expect(std.mem.find(u8, connected, "\"addresses\":[\"a\"],\"address\":\"a\",\"paired\":true,\"state\":\"busy\"") != null);
    // Offline keeps what is known.
    try std.testing.expect(d.apply(gpa, "phone", .{ .state = .offline }));
    const text = try d.render(gpa, &.{}, .{});
    defer gpa.free(text);
    try std.testing.expect(std.mem.find(u8, text, "\"addresses\":[\"a\"],\"address\":null,\"paired\":true,\"state\":\"offline\",\"job\":null,\"ffmpeg\":\"7.1.1\"") != null);
    try std.testing.expect(std.mem.find(u8, text, "\"rtt_ms\":null,\"last_seen\":100,\"version\":null,\"warning\":null}") != null);

    const phone_off: Entry = .{ .name = "phone", .addresses = &.{"a"}, .on = false };
    _ = try d.set(gpa, .{ .list = &.{ nas, phone_off } });
    try std.testing.expect(!d.remotes[0].paired);
    try std.testing.expect(d.remotes[1].paired);
    try std.testing.expectEqualStrings("7.1.1", d.remotes[1].caps.ffmpeg.?);
    const moved: Entry = .{ .name = "phone", .addresses = &.{ "c", "a" }, .on = true };
    // The same name again doesn't count.
    try std.testing.expect(try d.set(gpa, .{ .list = &.{ moved, phone_off } }));
    try std.testing.expect(!try d.set(gpa, .{ .list = &.{moved} }));
    try std.testing.expectEqual(1, d.config.list.len);
    try std.testing.expectEqualStrings("7.1.1", d.remotes[0].caps.ffmpeg.?);
    try std.testing.expect(!d.apply(gpa, "nas", .{ .state = .idle, .caps = try localCaps(gpa, two_encoders), .address = try gpa.dupe(u8, "b") }));
}

test "a device whose version doesn't go with this one says which side is old" {
    const gpa = std.testing.allocator;
    var d: Devices = .{};
    defer d.deinit(gpa);
    _ = try d.set(gpa, .{ .list = &.{.{ .name = "phone", .addresses = &.{"a"}, .on = true }} });
    d.remotes[0].paired = true;
    for ([_]?VersionIssue{ .too_old, .too_new, null }, [_][]const u8{ "too_old", "too_new", "unreachable" }) |issue, warning| {
        _ = d.apply(gpa, "phone", .{ .is_unreachable = true, .version_issue = issue });
        const text = try d.render(gpa, &.{}, .{});
        defer gpa.free(text);
        var expected: [32]u8 = undefined;
        try std.testing.expect(std.mem.find(u8, text, try std.fmt.bufPrint(&expected, "\"warning\":\"{s}\"", .{warning})) != null);
    }
}
