//! The device list from Tachytome's config, and `devices.json`, the file that shows it.

const std = @import("std");
const Capabilities = @import("Capabilities.zig");
const constants = @import("constants.zig");
const test_util = @import("test_util.zig");

const Devices = @This();
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const Stringify = std.json.Stringify;

/// What to do with a device that is on but cannot be reached.
pub const OnUnreachable = enum { next, stop };

/// One line of the list.
pub const Entry = struct {
    name: []const u8,
    address: []const u8,
    on: bool,
};

/// How a paired device that is on is doing.
pub const RemoteState = enum { offline, idle, busy, unpaired };

/// What is known about one device in the list besides `local`, where it is all defaults.
pub const Remote = struct {
    /// A key is stored here.
    paired: bool = false,
    /// `unpaired` is a device that no longer has the key.
    state: RemoteState = .offline,
    /// Kept while the device is offline or off.
    caps: Capabilities = .{},
    rtt_ms: ?u32 = null,
    last_seen: ?i64 = null,
};

/// What a connection learned about its device. Null `caps` and `last_seen` leave the known ones alone.
pub const Update = struct {
    state: RemoteState = .offline,
    caps: ?Capabilities = null,
    rtt_ms: ?u32 = null,
    last_seen: ?i64 = null,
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
            if (x.on != y.on or !std.mem.eql(u8, x.name, y.name) or !std.mem.eql(u8, x.address, y.address)) return false;
        }
        return true;
    }
};

config: Config = .{},
memory: ArenaAllocator.State = .init,
/// One per entry of `config.list`.
remotes: []Remote = &.{},
local: Capabilities = .{},
/// Whether `local` was probed from the `ffmpeg` in `PATH`, the one hosts get.
local_is_default: bool = true,
/// What the `ffmpeg` in `PATH` can do while `local` is another program.
default_caps: Capabilities = .{},

/// Frees the stored list.
pub fn deinit(d: *Devices, gpa: Allocator) void {
    d.memory.promote(gpa).deinit();
    for (d.remotes) |*remote| remote.caps.deinit(gpa);
    gpa.free(d.remotes);
    d.local.deinit(gpa);
    d.default_caps.deinit(gpa);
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

/// Index of the entry with this name and address.
pub fn indexOf(d: *const Devices, name: []const u8, address: []const u8) ?usize {
    for (d.config.list, 0..) |entry, i| {
        if (std.mem.eql(u8, entry.name, name) and std.mem.eql(u8, entry.address, address)) return i;
    }
    return null;
}

/// Stores what a connection learned and takes over its `caps`. Returns true when the device is in the list.
pub fn apply(d: *Devices, gpa: Allocator, name: []const u8, address: []const u8, update: Update) bool {
    const index = d.indexOf(name, address) orelse {
        if (update.caps) |caps| {
            var unused = caps;
            unused.deinit(gpa);
        }
        return false;
    };
    const remote = &d.remotes[index];
    remote.state = update.state;
    remote.rtt_ms = update.rtt_ms;
    if (update.last_seen) |at| remote.last_seen = at;
    if (update.caps) |caps| _ = replaceCaps(gpa, &remote.caps, caps);
    return true;
}

/// Marks a device whose connection was closed from here. Returns true when that changed something.
pub fn setOffline(d: *Devices, name: []const u8, address: []const u8) bool {
    const index = d.indexOf(name, address) orelse return false;
    const remote = &d.remotes[index];
    if (remote.state == .offline and remote.rtt_ms == null) return false;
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

/// Stores a copy of `next`, a device that keeps its name and address keeps what is known about it.
/// Returns false when it is what is stored already.
pub fn set(d: *Devices, gpa: Allocator, next: Config) Allocator.Error!bool {
    if (d.config.eql(next)) return false;
    var arena = ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const list = try a.alloc(Entry, next.list.len);
    for (next.list, list) |src, *dst| dst.* = .{
        .name = try a.dupe(u8, src.name),
        .address = try a.dupe(u8, src.address),
        .on = src.on,
    };
    const remotes = try gpa.alloc(Remote, list.len);
    for (list, remotes) |entry, *remote| {
        remote.* = .{};
        const old = d.indexOf(entry.name, entry.address) orelse continue;
        std.mem.swap(Remote, remote, &d.remotes[old]);
    }
    for (d.remotes) |*remote| remote.caps.deinit(gpa);
    gpa.free(d.remotes);
    d.remotes = remotes;
    d.memory.promote(gpa).deinit();
    d.memory = arena.state;
    d.config = .{ .list = list, .grace_s = next.grace_s, .on_unreachable = next.on_unreachable };
    return true;
}

/// The JSON of `devices.json`, caller frees. `local` is `busy` with `local_job` while it renders one.
pub fn render(d: *const Devices, gpa: Allocator, local_job: ?[]const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    var jw: Stringify = .{ .writer = &aw.writer };
    try jw.beginObject();
    try jw.objectField("version");
    try jw.write(constants.devices_version);
    try jw.objectField("devices");
    try jw.beginArray();
    for (d.config.list, d.remotes) |entry, remote| try writeEntry(&jw, entry, remote, d.local, local_job);
    try jw.endArray();
    try jw.endObject();
    try aw.writer.writeByte('\n');
    return aw.toOwnedSlice();
}

fn writeEntry(jw: *Stringify, entry: Entry, remote: Remote, local: Capabilities, local_job: ?[]const u8) !void {
    const is_local = std.mem.eql(u8, entry.name, constants.local_device_name);
    const job = if (is_local) local_job else null;
    const state: []const u8 = if (!entry.on) "off" else if (job != null) "busy" else if (is_local) "idle" else if (!remote.paired) "unpaired" else @tagName(remote.state);
    const caps = if (is_local) local else remote.caps;
    try jw.beginObject();
    try jw.objectField("name");
    try jw.write(entry.name);
    try jw.objectField("address");
    try jw.write(entry.address);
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
    try jw.endObject();
}

test "an empty list renders an empty file" {
    const gpa = std.testing.allocator;
    var d: Devices = .{};
    defer d.deinit(gpa);
    const text = try d.render(gpa, null);
    defer gpa.free(text);
    try std.testing.expectEqualStrings("{\"version\":1,\"devices\":[]}\n", text);
}

test "local is idle, the others unpaired, and a device that is off says off" {
    const gpa = std.testing.allocator;
    var d: Devices = .{};
    defer d.deinit(gpa);
    const list = [_]Entry{
        .{ .name = "local", .address = "", .on = true },
        .{ .name = "phone", .address = "192.168.1.5", .on = true },
        .{ .name = "nas", .address = "nas:5000", .on = false },
        .{ .name = "local", .address = "", .on = false },
    };
    _ = try d.set(gpa, .{ .list = &list });
    const text = try d.render(gpa, null);
    defer gpa.free(text);
    const tail = ",\"job\":null,\"ffmpeg\":null,\"encoders\":[],\"features\":[],\"rtt_ms\":null,\"last_seen\":null}";
    const expected = "{\"version\":1,\"devices\":[" ++
        "{\"name\":\"local\",\"address\":\"\",\"paired\":false,\"state\":\"idle\"" ++ tail ++ "," ++
        "{\"name\":\"phone\",\"address\":\"192.168.1.5\",\"paired\":false,\"state\":\"unpaired\"" ++ tail ++ "," ++
        "{\"name\":\"nas\",\"address\":\"nas:5000\",\"paired\":false,\"state\":\"off\"" ++ tail ++ "," ++
        "{\"name\":\"local\",\"address\":\"\",\"paired\":false,\"state\":\"off\"" ++ tail ++ "]}\n";
    try std.testing.expectEqualStrings(expected, text);
}

test "set stores a copy, replaces the old list and reports whether it changed" {
    const gpa = std.testing.allocator;
    var d: Devices = .{};
    defer d.deinit(gpa);
    var name = "phone".*;
    const first = [_]Entry{.{ .name = &name, .address = "a", .on = true }};
    try std.testing.expect(try d.set(gpa, .{ .list = &first, .grace_s = 30, .on_unreachable = .stop }));
    name[0] = 'X';
    try std.testing.expectEqualStrings("phone", d.config.list[0].name);
    try std.testing.expectEqual(@as(u32, 30), d.config.grace_s);
    try std.testing.expectEqual(OnUnreachable.stop, d.config.on_unreachable);
    try std.testing.expect(!try d.set(gpa, d.config));
    const same = [_]Entry{.{ .name = "phone", .address = "a", .on = true }};
    try std.testing.expect(!try d.set(gpa, .{ .list = &same, .grace_s = 30, .on_unreachable = .stop }));
    const off = [_]Entry{.{ .name = "phone", .address = "a", .on = false }};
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
        .{ .name = "local", .address = "", .on = true },
        .{ .name = "phone", .address = "a", .on = true },
    };
    _ = try d.set(gpa, .{ .list = &list });
    try std.testing.expect(d.setLocal(gpa, try localCaps(gpa, two_encoders)));
    const text = try d.render(gpa, null);
    defer gpa.free(text);
    const expected = "{\"version\":1,\"devices\":[" ++
        "{\"name\":\"local\",\"address\":\"\",\"paired\":false,\"state\":\"idle\",\"job\":null," ++
        "\"ffmpeg\":\"7.1.1\",\"encoders\":[\"libx264\",\"aac\"],\"features\":[\"setts\"],\"rtt_ms\":null,\"last_seen\":null}," ++
        "{\"name\":\"phone\",\"address\":\"a\",\"paired\":false,\"state\":\"unpaired\",\"job\":null," ++
        "\"ffmpeg\":null,\"encoders\":[],\"features\":[],\"rtt_ms\":null,\"last_seen\":null}]}\n";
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

test "local is busy with the job it renders" {
    const gpa = std.testing.allocator;
    var d: Devices = .{};
    defer d.deinit(gpa);
    const list = [_]Entry{
        .{ .name = "local", .address = "", .on = true },
        .{ .name = "phone", .address = "a", .on = true },
    };
    _ = try d.set(gpa, .{ .list = &list });
    const text = try d.render(gpa, "j1");
    defer gpa.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"name\":\"local\",\"address\":\"\",\"paired\":false,\"state\":\"busy\",\"job\":\"j1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"state\":\"unpaired\",\"job\":null") != null);
}

test "what a connection learned shows, and survives turning the device off and moving it" {
    const gpa = std.testing.allocator;
    var d: Devices = .{};
    defer d.deinit(gpa);
    const phone: Entry = .{ .name = "phone", .address = "a", .on = true };
    const nas: Entry = .{ .name = "nas", .address = "b", .on = true };
    _ = try d.set(gpa, .{ .list = &.{ phone, nas } });
    d.remotes[0].paired = true;
    try std.testing.expect(d.apply(gpa, "phone", "a", .{ .state = .busy, .caps = try localCaps(gpa, two_encoders), .rtt_ms = 3, .last_seen = 100 }));
    // Offline keeps what is known.
    try std.testing.expect(d.apply(gpa, "phone", "a", .{ .state = .offline }));
    const text = try d.render(gpa, null);
    defer gpa.free(text);
    try std.testing.expect(std.mem.find(u8, text, "\"address\":\"a\",\"paired\":true,\"state\":\"offline\",\"job\":null,\"ffmpeg\":\"7.1.1\"") != null);
    try std.testing.expect(std.mem.find(u8, text, "\"rtt_ms\":null,\"last_seen\":100}") != null);

    const phone_off: Entry = .{ .name = "phone", .address = "a", .on = false };
    _ = try d.set(gpa, .{ .list = &.{ nas, phone_off } });
    try std.testing.expect(!d.remotes[0].paired);
    try std.testing.expect(d.remotes[1].paired);
    try std.testing.expectEqualStrings("7.1.1", d.remotes[1].caps.ffmpeg.?);
    // Another address is another device.
    _ = try d.set(gpa, .{ .list = &.{.{ .name = "phone", .address = "c", .on = true }} });
    try std.testing.expectEqual(null, d.remotes[0].caps.ffmpeg);
    try std.testing.expect(!d.apply(gpa, "phone", "a", .{ .state = .idle, .caps = try localCaps(gpa, two_encoders) }));
}
