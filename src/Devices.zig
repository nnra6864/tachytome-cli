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
local: Capabilities = .{},

/// Frees the stored list.
pub fn deinit(d: *Devices, gpa: Allocator) void {
    d.memory.promote(gpa).deinit();
    d.local.deinit(gpa);
    d.* = undefined;
}

/// Stores what ffmpeg on this machine can do and takes over `caps`. Returns false when it is what is stored already.
pub fn setLocal(d: *Devices, gpa: Allocator, caps: Capabilities) bool {
    var next = caps;
    if (d.local.eql(next)) {
        next.deinit(gpa);
        return false;
    }
    d.local.deinit(gpa);
    d.local = next;
    return true;
}

/// Stores a copy of `next`. Returns false when it is what is stored already.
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
    d.memory.promote(gpa).deinit();
    d.memory = arena.state;
    d.config = .{ .list = list, .grace_s = next.grace_s, .on_unreachable = next.on_unreachable };
    return true;
}

/// The JSON of `devices.json`, caller frees. Nothing is paired or connected yet, so only `local` has
/// capabilities, and it is `busy` with `local_job` while it renders one.
pub fn render(d: *const Devices, gpa: Allocator, local_job: ?[]const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    var jw: Stringify = .{ .writer = &aw.writer };
    try jw.beginObject();
    try jw.objectField("version");
    try jw.write(constants.devices_version);
    try jw.objectField("devices");
    try jw.beginArray();
    for (d.config.list) |entry| try writeEntry(&jw, entry, d.local, local_job);
    try jw.endArray();
    try jw.endObject();
    try aw.writer.writeByte('\n');
    return aw.toOwnedSlice();
}

fn writeEntry(jw: *Stringify, entry: Entry, local: Capabilities, local_job: ?[]const u8) !void {
    const is_local = std.mem.eql(u8, entry.name, constants.local_device_name);
    const job = if (is_local) local_job else null;
    const state: []const u8 = if (!entry.on) "off" else if (job != null) "busy" else if (is_local) "idle" else "offline";
    const caps: Capabilities = if (is_local) local else .{};
    try jw.beginObject();
    try jw.objectField("name");
    try jw.write(entry.name);
    try jw.objectField("address");
    try jw.write(entry.address);
    try jw.objectField("paired");
    try jw.write(false);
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
    try jw.write(null);
    try jw.objectField("last_seen");
    try jw.write(null);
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

test "local is idle, the others offline, and a device that is off says off" {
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
        "{\"name\":\"phone\",\"address\":\"192.168.1.5\",\"paired\":false,\"state\":\"offline\"" ++ tail ++ "," ++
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
        "{\"name\":\"phone\",\"address\":\"a\",\"paired\":false,\"state\":\"offline\",\"job\":null," ++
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
    try std.testing.expect(std.mem.indexOf(u8, text, "\"state\":\"offline\",\"job\":null") != null);
}
