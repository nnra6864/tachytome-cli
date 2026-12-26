//! `daemon/guests.json`, the renders other machines gave this one, for the panel of `tachytome`. A farm's own
//! `queue.json` and `devices.json` leave them out.

const std = @import("std");
const atomic_file = @import("atomic_file.zig");
const constants = @import("constants.zig");
const Guest = @import("Guest.zig");
const Guests = @import("Guests.zig");
const log = @import("log.zig");

const GuestList = @This();
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// How far one is, seen from this machine.
pub const State = enum { receiving, waiting, sending, rendering, paused, done, failed };

/// One render. `device` is null while no machine has it, `progress` is as in `jobs/<id>.json`.
pub const Entry = struct {
    id: []const u8,
    host: []const u8,
    state: State,
    device: ?[]const u8 = null,
    progress: ?[]const u8 = null,
};

/// The file.
pub const File = struct {
    version: u32 = constants.guest_list_version,
    guests: []const Entry = &.{},
};

/// What the file has, null before the first one.
written: ?u64 = null,
looked_ms: i64 = 0,

/// Call every tick. Writes the file when something changed, at most once per `constants.guest_list_interval_ms`.
pub fn poll(list: *GuestList, io: Io, gpa: Allocator, dir: Io.Dir, guests: *Guests, now_ms: i64) void {
    if (list.written != null and now_ms - list.looked_ms < constants.guest_list_interval_ms) return;
    list.looked_ms = now_ms;
    const text = render(gpa, guests) catch |e| return log.warn("cannot list the renders of others: {t}", .{e});
    defer gpa.free(text);
    const hash = std.hash.Wyhash.hash(0, text);
    if (list.written == hash) return;
    atomic_file.write(io, dir, constants.guest_list_name, text) catch |e| return log.warn("could not write {s}: {t}", .{ constants.guest_list_name, e });
    list.written = hash;
}

/// The JSON, caller frees.
fn render(gpa: Allocator, guests: *Guests) Allocator.Error![]u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    guests.lock();
    defer guests.unlock();
    var entries: std.ArrayList(Entry) = .empty;
    for (guests.list.items) |guest| {
        if (guest.dropping or guest.returning) continue;
        try entries.append(arena.allocator(), entryOf(guest));
    }
    return std.json.Stringify.valueAlloc(gpa, File{ .guests = entries.items }, .{});
}

fn entryOf(guest: *const Guest) Entry {
    const state: State = switch (guest.state) {
        .uploading => .receiving,
        .ready => if (guest.on != null) .sending else .waiting,
        .rendering => if (guest.want_paused) .paused else .rendering,
        .done => .done,
        .failed => .failed,
    };
    const is_running = state == .rendering or state == .paused;
    return .{
        .id = guest.offer.id,
        .host = guest.host,
        .state = state,
        .device = guest.on orelse if (is_running) constants.local_device_name else null,
        .progress = if (is_running and guest.progress_length > 0) guest.progress[0..guest.progress_length] else null,
    };
}

test "the renders of others are listed with the machine that has them, and written only when they changed" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var guests = try Guests.init(gpa, io, tmp.dir);
    defer guests.deinit();
    var list: GuestList = .{};
    list.poll(io, gpa, tmp.dir, &guests, 0);
    var buf: [1024]u8 = undefined;
    try std.testing.expectEqualStrings("{\"version\":1,\"guests\":[]}", try tmp.dir.readFile(io, constants.guest_list_name, &buf));

    try std.testing.expectEqual(null, guests.offer("desk", "", .{ .id = "a", .args = &.{ "ffmpeg", "{input}", "{output}" }, .url = "https://h/x", .output_ext = ".mkv" }));
    const guest = guests.list.items[0];
    try std.testing.expectEqual(.waiting, entryOf(guest).state);
    try std.testing.expectEqual(null, entryOf(guest).device);
    _ = try guest.setOn(gpa, "phone");
    try std.testing.expectEqual(.sending, entryOf(guest).state);
    guest.state = .rendering;
    try std.testing.expectEqualStrings("phone", entryOf(guest).device.?);
    _ = try guest.setOn(gpa, null);
    try std.testing.expectEqualStrings("local", entryOf(guest).device.?);

    list.poll(io, gpa, tmp.dir, &guests, constants.guest_list_interval_ms - 1);
    try std.testing.expectEqualStrings("{\"version\":1,\"guests\":[]}", try tmp.dir.readFile(io, constants.guest_list_name, &buf));
    list.poll(io, gpa, tmp.dir, &guests, constants.guest_list_interval_ms);
    try std.testing.expectEqualStrings("{\"version\":1,\"guests\":[{\"id\":\"a\",\"host\":\"desk\",\"state\":\"rendering\",\"device\":\"local\",\"progress\":null}]}", try tmp.dir.readFile(io, constants.guest_list_name, &buf));
}
