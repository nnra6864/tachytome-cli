//! The status a device sends its hosts over a session: whether it renders something, and what its ffmpeg can do.

const std = @import("std");
const Capabilities = @import("Capabilities.zig");

const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;

const Wire = struct {
    busy: bool,
    ffmpeg: ?[]const u8 = null,
    encoders: []const []const u8 = &.{},
    features: []const []const u8 = &.{},
};

/// A parsed status, the caller owns `caps`.
pub const Status = struct {
    busy: bool,
    caps: Capabilities,
};

/// The JSON of a status, caller frees.
pub fn render(gpa: Allocator, busy: bool, caps: Capabilities) Allocator.Error![]u8 {
    return std.json.Stringify.valueAlloc(gpa, Wire{
        .busy = busy,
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
    return .{ .busy = wire.busy, .caps = .{
        .ffmpeg = wire.ffmpeg,
        .encoders = wire.encoders,
        .features = wire.features,
        .memory = arena.state,
    } };
}

test "a status round trips, also before ffmpeg was probed" {
    const gpa = std.testing.allocator;
    const full: Capabilities = .{ .ffmpeg = "8.0", .encoders = &.{ "libx264", "aac" }, .features = &.{"setts"} };
    for ([_]Capabilities{ full, .{} }, [_]bool{ true, false }) |caps, busy| {
        const text = try render(gpa, busy, caps);
        defer gpa.free(text);
        var status = try parse(gpa, text);
        defer status.caps.deinit(gpa);
        try std.testing.expectEqual(busy, status.busy);
        try std.testing.expect(caps.eql(status.caps));
    }
}

test "unknown fields are ignored and a broken status is an error" {
    const gpa = std.testing.allocator;
    var status = try parse(gpa, "{\"busy\":false,\"battery\":50}");
    status.caps.deinit(gpa);
    for ([_][]const u8{ "", "{}", "[]", "{\"busy\":false,\"encoders\":[1]}" }) |bad| {
        try std.testing.expect(std.meta.isError(parse(gpa, bad)));
    }
}
