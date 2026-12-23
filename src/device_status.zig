//! The status a device sends its hosts over a session: whether it takes a job, what its ffmpeg can do, and on a farm
//! which machines are behind it.

const std = @import("std");
const Capabilities = @import("Capabilities.zig");
const Guests = @import("Guests.zig");
const Machine = @import("Machine.zig");

const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;

const Wire = struct {
    busy: bool,
    paused: bool = false,
    slots: u32 = 1,
    ffmpeg: ?[]const u8 = null,
    encoders: []const []const u8 = &.{},
    features: []const []const u8 = &.{},
};

const WireProfile = struct {
    id: []const u8 = "",
    version: []const u8 = "",
    /// Only a farm has it.
    machines: ?[]const WireMachine = null,
};

const WireMachine = struct {
    id: []const u8 = "",
    via: []const []const u8 = &.{},
    free: bool = false,
    ffmpeg: ?[]const u8 = null,
    encoders: []const []const u8 = &.{},
    features: []const []const u8 = &.{},
};

/// Which install a device is, and the machines behind it if it is a farm.
pub const Profile = struct {
    /// Its install id in hex, empty before 0.0.7.
    id: []const u8 = "",
    /// Its daemon's version, empty before 0.0.7.
    version: []const u8 = "",
    /// Null for a device that renders its jobs itself.
    machines: ?[]const Machine = null,
    memory: ArenaAllocator.State = .init,

    /// Whether it hands its jobs on to others.
    pub fn isFarm(profile: Profile) bool {
        return profile.machines != null;
    }

    /// Frees what `parse` gave.
    pub fn deinit(profile: *Profile, gpa: Allocator) void {
        profile.memory.promote(gpa).deinit();
        profile.* = undefined;
    }
};

/// A parsed status, the caller owns `caps` and `profile`.
pub const Status = struct {
    room: Guests.Room,
    caps: Capabilities,
    profile: Profile,
};

/// The JSON of a status, caller frees. `caps` is what an older host goes by.
pub fn render(gpa: Allocator, room: Guests.Room, caps: Capabilities, profile: Profile) Allocator.Error![]u8 {
    var arena: ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const machines: ?[]WireMachine = if (profile.machines) |list| try arena.allocator().alloc(WireMachine, list.len) else null;
    if (machines) |list| for (profile.machines.?, list) |from, *to| {
        to.* = .{ .id = from.id, .via = from.via, .free = from.free, .ffmpeg = from.caps.ffmpeg, .encoders = from.caps.encoders, .features = from.caps.features };
    };
    return std.json.Stringify.valueAlloc(gpa, .{
        .busy = room.busy,
        .paused = room.paused,
        .slots = room.slots,
        .ffmpeg = caps.ffmpeg,
        .encoders = caps.encoders,
        .features = caps.features,
        .id = profile.id,
        .version = profile.version,
        .machines = machines,
    }, .{});
}

/// Reads what `render` wrote. Fields a newer device adds are ignored.
pub fn parse(gpa: Allocator, text: []const u8) !Status {
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .allocate = .alloc_always };
    var arena: ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const wire = try std.json.parseFromSliceLeaky(Wire, arena.allocator(), text, options);
    var profile_arena: ArenaAllocator = .init(gpa);
    errdefer profile_arena.deinit();
    const more = try std.json.parseFromSliceLeaky(WireProfile, profile_arena.allocator(), text, options);
    const machines: ?[]Machine = if (more.machines) |list| try profile_arena.allocator().alloc(Machine, list.len) else null;
    if (machines) |list| for (more.machines.?, list) |from, *to| {
        to.* = .{ .id = from.id, .via = from.via, .free = from.free, .caps = .{ .ffmpeg = from.ffmpeg, .encoders = from.encoders, .features = from.features } };
    };
    return .{
        .room = .{ .busy = wire.busy, .paused = wire.paused, .slots = wire.slots },
        .caps = .{ .ffmpeg = wire.ffmpeg, .encoders = wire.encoders, .features = wire.features, .memory = arena.state },
        .profile = .{ .id = more.id, .version = more.version, .machines = machines, .memory = profile_arena.state },
    };
}

test "a status round trips, also before ffmpeg was probed" {
    const gpa = std.testing.allocator;
    const full: Capabilities = .{ .ffmpeg = "8.0", .encoders = &.{ "libx264", "aac" }, .features = &.{"setts"} };
    const machines = [_]Machine{ .{ .id = "w", .via = &.{"f"}, .free = true, .caps = full }, .{ .id = "" } };
    const farm: Profile = .{ .id = "me", .version = "0.0.7", .machines = &machines };
    for ([_]Capabilities{ full, .{} }, [_]Guests.Room{ .{ .busy = true, .paused = true }, .{ .busy = false, .paused = false, .slots = 3 } }, [_]Profile{ .{}, farm }) |caps, room, profile| {
        const text = try render(gpa, room, caps, profile);
        defer gpa.free(text);
        var status = try parse(gpa, text);
        defer status.caps.deinit(gpa);
        defer status.profile.deinit(gpa);
        try std.testing.expectEqual(room, status.room);
        try std.testing.expect(caps.eql(status.caps));
        try std.testing.expectEqualStrings(profile.id, status.profile.id);
        try std.testing.expectEqualStrings(profile.version, status.profile.version);
        try std.testing.expectEqual(profile.isFarm(), status.profile.isFarm());
        if (profile.machines) |list| try std.testing.expect(Machine.eqlAll(list, status.profile.machines.?));
    }
}

test "unknown fields are ignored and a broken status is an error" {
    const gpa = std.testing.allocator;
    var status = try parse(gpa, "{\"busy\":false,\"battery\":50}");
    try std.testing.expectEqual(Guests.Room{ .busy = false, .paused = false }, status.room);
    try std.testing.expect(!status.profile.isFarm());
    status.caps.deinit(gpa);
    status.profile.deinit(gpa);
    for ([_][]const u8{ "", "{}", "[]", "{\"busy\":false,\"encoders\":[1]}", "{\"busy\":false,\"machines\":[1]}" }) |bad| {
        try std.testing.expect(std.meta.isError(parse(gpa, bad)));
    }
}
