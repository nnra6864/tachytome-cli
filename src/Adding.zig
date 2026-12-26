//! Adds a device with the code it shows, for `tachytome add` and the panel: asks the daemon to pair,
//! gives the device another name if its own is taken, and puts it in the list once it paired.

const std = @import("std");
const constants = @import("constants.zig");
const device_list = @import("device_list.zig");
const Devices = @import("Devices.zig");
const inbox = @import("inbox.zig");
const pair_command = @import("pair_command.zig");
const pairing_file = @import("pairing_file.zig");

const Adding = @This();
const Allocator = std.mem.Allocator;
const Io = std.Io;

place: Place,
/// Not copied, like `wanted`.
address: []const u8,
/// What to call it, null for its own name.
wanted: ?[]const u8,
/// The attempt `pairing.json` showed before this one.
before: ?Mark,
tries: usize = 0,
started_ms: i64,

/// The folders a client of the daemon needs.
pub const Place = struct {
    io: Io,
    state: Io.Dir,
    daemon: Io.Dir,
    in: Io.Dir,

    pub fn send(place: *const Place, gpa: Allocator, message: anytype) !void {
        try inbox.write(place.io, gpa, place.in, Io.Clock.real.now(place.io).toMilliseconds(), pair_command.ownPid(), message);
    }

    /// Null when it isn't there or can't be read yet. Lives in `arena`.
    pub fn readFile(place: *const Place, comptime T: type, arena: Allocator, name: []const u8) ?T {
        return place.readLargeFile(T, arena, name, constants.device_list_max_bytes);
    }

    /// The same for one that may have up to `max_bytes`.
    pub fn readLargeFile(place: *const Place, comptime T: type, arena: Allocator, name: []const u8, max_bytes: usize) ?T {
        const text = place.daemon.readFileAlloc(place.io, name, arena, .limited(max_bytes)) catch return null;
        return std.json.parseFromSliceLeaky(T, arena, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch null;
    }

    /// Stores the device list and has the daemon read it.
    pub fn save(place: *const Place, arena: Allocator, list: []const Devices.Entry) !void {
        try device_list.write(arena, place.io, place.state, list);
        try place.send(arena, .{ .type = "list" });
    }

    /// Unpairs the device `name` and takes it off the list, false when it isn't in there.
    pub fn remove(place: *const Place, arena: Allocator, name: []const u8) !bool {
        const list = try device_list.read(arena, place.io, place.state);
        const rest = try device_list.without(arena, list, name) orelse return false;
        // While the daemon still knows its address, so the device hears of it too.
        try place.send(arena, .{ .type = "unpair", .name = name });
        try place.save(arena, rest);
        return true;
    }

    /// Turns the device `name` on or off, false when it isn't in the list.
    pub fn turn(place: *const Place, arena: Allocator, name: []const u8, on: bool) !bool {
        const list = try device_list.read(arena, place.io, place.state);
        try place.save(arena, try device_list.turned(arena, list, name, on) orelse return false);
        return true;
    }
};

/// How it went. The texts live in the arena `poll` got.
pub const Result = union(enum) {
    added: []const u8,
    /// Another device has this name, and every other one that was tried.
    taken: []const u8,
    failed: []const u8,

    pub fn text(result: Result, arena: Allocator) Allocator.Error![]const u8 {
        return switch (result) {
            .added => |name| std.fmt.allocPrint(arena, "Added {s}\n", .{name}),
            .taken => |name| std.fmt.allocPrint(arena, "Not added: another device is called {s}\n", .{name}),
            .failed => |reason| std.fmt.allocPrint(arena, "Not added: {s}\n", .{reason}),
        };
    }
};

/// The parts of `pairing.json` that say how it went.
const Paired = struct {
    taken: ?struct { name: []const u8 } = null,
    last: ?Last = null,

    const Last = struct {
        at: i64,
        name: []const u8,
        address: ?[]const u8 = null,
        ok: bool,
        @"error": ?[]const u8 = null,
    };
};

/// Tells one attempt from another.
const Mark = struct {
    at: i64,
    ok: bool,
    name_hash: u64,
    /// Another device may have failed the same way in the same second.
    address_hash: u64,

    fn of(last: Paired.Last) Mark {
        return .{ .at = last.at, .ok = last.ok, .name_hash = std.hash.Wyhash.hash(0, last.name), .address_hash = std.hash.Wyhash.hash(0, last.address orelse "") };
    }
};

/// Asks the daemon to pair with `address`. Fails on a device list that can't be read, before anything pairs.
pub fn start(place: Place, arena: Allocator, address: []const u8, code: []const u8, wanted: ?[]const u8) !Adding {
    _ = try device_list.read(arena, place.io, place.state);
    const paired = place.readFile(Paired, arena, constants.pairing_name) orelse Paired{};
    try place.send(arena, .{ .type = "pair", .address = address, .code = code });
    return .{
        .place = place,
        .address = address,
        .wanted = wanted,
        .before = if (paired.last) |last| .of(last) else null,
        .started_ms = awakeMs(place.io),
    };
}

/// Call every `constants.pair_poll_ms` until it isn't null.
pub fn poll(adding: *Adding, arena: Allocator) !?Result {
    if (awakeMs(adding.place.io) - adding.started_ms >= constants.add_wait_ms) return .{ .failed = "no answer" };
    const paired = adding.place.readFile(Paired, arena, constants.pairing_name) orelse return null;
    const last = paired.last orelse return null;
    // One without an address is a host that paired with this machine.
    if (last.address == null) return null;
    if (adding.before) |before| if (std.meta.eql(before, Mark.of(last))) return null;
    if (last.ok) {
        const name = adding.wanted orelse last.name;
        if (!std.mem.eql(u8, name, last.name)) try adding.place.send(arena, .{ .type = "rename", .name = last.name, .to = name });
        const list = try device_list.read(arena, adding.place.io, adding.place.state);
        try adding.place.save(arena, try device_list.with(arena, list, name, adding.address));
        return .{ .added = name };
    }
    const taken = paired.taken orelse return .{ .failed = pairing_file.describe(last.@"error" orelse "failed") };
    // Containers and phones often share one name, nobody has to pick another.
    adding.tries += 1;
    if (adding.tries > constants.add_name_tries or (adding.tries > 1 and adding.wanted != null)) {
        try adding.place.send(arena, .{ .type = "pair_drop" });
        return .{ .taken = adding.wanted orelse taken.name };
    }
    adding.before = .of(last);
    try adding.place.send(arena, .{ .type = "pair_keep", .to = adding.wanted orelse try std.fmt.allocPrint(arena, "{s}-{d}", .{ taken.name, adding.tries + 1 }) });
    return null;
}

fn awakeMs(io: Io) i64 {
    return Io.Clock.awake.now(io).toMilliseconds();
}

test "attempts in the same second are told apart by their address" {
    const first: Paired.Last = .{ .at = 5, .name = "", .address = "10.0.0.2", .ok = false };
    var second = first;
    try std.testing.expectEqual(Mark.of(first), Mark.of(second));
    second.address = "10.0.0.3";
    try std.testing.expect(!std.meta.eql(Mark.of(first), Mark.of(second)));
}
