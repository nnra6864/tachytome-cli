//! `device_list.json` in the state dir, the device list Tachytome keeps and `tachytome add` and `remove` change.
//! Clients send it to the daemon, on a machine without mpv the daemon reads it itself.

const std = @import("std");
const atomic_file = @import("atomic_file.zig");
const constants = @import("constants.zig");
const Devices = @import("Devices.zig");

const Allocator = std.mem.Allocator;
const Entry = Devices.Entry;
const Io = std.Io;

const File = struct {
    version: u32 = constants.device_list_version,
    list: []const Entry,
};

const here: Entry = .{ .name = constants.local_device_name, .addresses = &.{}, .on = true };

/// The list, with `local` at the end if it isn't in there, like Tachytome reads it. A missing file is only `local`.
/// Lives in `arena`.
pub fn read(arena: Allocator, io: Io, state: Io.Dir) ![]const Entry {
    const text = state.readFileAlloc(io, constants.device_list_name, arena, .limited(constants.device_list_max_bytes)) catch |e| switch (e) {
        error.FileNotFound => return arena.dupe(Entry, &.{here}),
        else => return e,
    };
    const file = try std.json.parseFromSliceLeaky(File, arena, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    if (file.version != constants.device_list_version) return error.UnsupportedVersion;
    if (find(file.list, constants.local_device_name) != null) return file.list;
    return std.mem.concat(arena, Entry, &.{ file.list, &.{here} });
}

/// Replaces the list.
pub fn write(gpa: Allocator, io: Io, state: Io.Dir, list: []const Entry) !void {
    const text = try std.json.Stringify.valueAlloc(gpa, File{ .list = list }, .{});
    defer gpa.free(text);
    try atomic_file.write(io, state, constants.device_list_name, text);
}

/// `list` with the device `name` at `address`. One that is in there already gets the address too.
pub fn with(arena: Allocator, list: []const Entry, name: []const u8, address: []const u8) Allocator.Error![]const Entry {
    const index = find(list, name) orelse return std.mem.concat(arena, Entry, &.{ list, &.{.{ .name = name, .addresses = try arena.dupe([]const u8, &.{address}), .on = true }} });
    for (list[index].addresses) |known| if (std.mem.eql(u8, known, address)) return list;
    const copy = try arena.dupe(Entry, list);
    copy[index].addresses = try std.mem.concat(arena, []const u8, &.{ list[index].addresses, &.{address} });
    return copy;
}

/// `list` without the device `name`, null when it isn't in there.
pub fn without(arena: Allocator, list: []const Entry, name: []const u8) Allocator.Error!?[]const Entry {
    const index = find(list, name) orelse return null;
    return try std.mem.concat(arena, Entry, &.{ list[0..index], list[index + 1 ..] });
}

/// `list` with the device `name` on or off, null when it isn't in there.
pub fn turned(arena: Allocator, list: []const Entry, name: []const u8, on: bool) Allocator.Error!?[]const Entry {
    const index = find(list, name) orelse return null;
    const copy = try arena.dupe(Entry, list);
    copy[index].on = on;
    return copy;
}

fn find(list: []const Entry, name: []const u8) ?usize {
    for (list, 0..) |entry, i| if (std.mem.eql(u8, entry.name, name)) return i;
    return null;
}

test "the list round trips, a missing one is only this machine" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var list = try read(arena, io, tmp.dir);
    try std.testing.expectEqual(1, list.len);
    list = try with(arena, list, "desk", "10.0.0.2");
    list = try with(arena, list, "desk", "10.0.0.2");
    list = try with(arena, list, "desk", "100.64.0.2:23801");
    try write(std.testing.allocator, io, tmp.dir, list);
    list = try read(arena, io, tmp.dir);
    try std.testing.expectEqual(2, list.len);
    try std.testing.expectEqualStrings("local", list[0].name);
    try std.testing.expectEqualStrings("desk", list[1].name);
    try std.testing.expectEqual(2, list[1].addresses.len);
    try std.testing.expect(!(try turned(arena, list, "desk", false)).?[1].on);
    try std.testing.expectEqual(null, try turned(arena, list, "phone", false));
    try std.testing.expectEqual(null, try without(arena, list, "phone"));
    try std.testing.expectEqual(1, (try without(arena, list, "desk")).?.len);
}

test "what Tachytome writes is read, a broken or newer file is an error" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try tmp.dir.writeFile(io, .{ .sub_path = constants.device_list_name, .data = "{\"list\":[{\"on\":false,\"name\":\"desk\",\"addresses\":[\"a\"]}],\"version\":1}" });
    const list = try read(arena.allocator(), io, tmp.dir);
    try std.testing.expect(!list[0].on);
    try std.testing.expectEqualStrings("local", list[1].name);
    for ([_][]const u8{ "", "{\"list\":[],\"version\":2}" }) |bad| {
        try tmp.dir.writeFile(io, .{ .sub_path = constants.device_list_name, .data = bad });
        try std.testing.expect(std.meta.isError(read(arena.allocator(), io, tmp.dir)));
    }
}
