//! The status a device sends its hosts over a session: whether it takes a job, and what its ffmpeg can do.

const std = @import("std");
const Capabilities = @import("Capabilities.zig");
const Guests = @import("Guests.zig");

const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;

const Wire = struct {
    busy: bool,
    paused: bool = false,
    slots: u32 = 1,
    farm: bool = false,
    ffmpeg: ?[]const u8 = null,
    encoders: []const []const u8 = &.{},
    features: []const []const u8 = &.{},
};

/// A parsed status, the caller owns `caps`.
pub const Status = struct {
    room: Guests.Room,
    is_farm: bool,
    caps: Capabilities,
};

/// The JSON of a status, caller frees.
pub fn render(gpa: Allocator, room: Guests.Room, is_farm: bool, caps: Capabilities) Allocator.Error![]u8 {
    return std.json.Stringify.valueAlloc(gpa, Wire{
        .busy = room.busy,
        .paused = room.paused,
        .slots = room.slots,
        .farm = is_farm,
        .ffmpeg = caps.ffmpeg,
        .encoders = caps.encoders,
        .features = caps.features,
    }, .{});
}

/// Reads what `render` wrote. Fields a newer device adds are ignored.
pub fn parse(gpa: Allocator, text: []const u8) !Status {
    var arena = ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const wire = try std.json.parseFromSliceLeaky(Wire, arena.allocator(), text, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
    return .{ .room = .{ .busy = wire.busy, .paused = wire.paused, .slots = wire.slots }, .is_farm = wire.farm, .caps = .{
        .ffmpeg = wire.ffmpeg,
        .encoders = wire.encoders,
        .features = wire.features,
        .memory = arena.state,
    } };
}

test "a status round trips, also before ffmpeg was probed" {
    const gpa = std.testing.allocator;
    const full: Capabilities = .{ .ffmpeg = "8.0", .encoders = &.{ "libx264", "aac" }, .features = &.{"setts"} };
    for ([_]Capabilities{ full, .{} }, [_]Guests.Room{ .{ .busy = true, .paused = true }, .{ .busy = false, .paused = false, .slots = 3 } }) |caps, room| {
        const text = try render(gpa, room, room.slots > 1, caps);
        defer gpa.free(text);
        var status = try parse(gpa, text);
        defer status.caps.deinit(gpa);
        try std.testing.expectEqual(room, status.room);
        try std.testing.expectEqual(room.slots > 1, status.is_farm);
        try std.testing.expect(caps.eql(status.caps));
    }
}

test "unknown fields are ignored and a broken status is an error" {
    const gpa = std.testing.allocator;
    var status = try parse(gpa, "{\"busy\":false,\"battery\":50}");
    try std.testing.expectEqual(Guests.Room{ .busy = false, .paused = false }, status.room);
    status.caps.deinit(gpa);
    for ([_][]const u8{ "", "{}", "[]", "{\"busy\":false,\"encoders\":[1]}" }) |bad| {
        try std.testing.expect(std.meta.isError(parse(gpa, bad)));
    }
}
