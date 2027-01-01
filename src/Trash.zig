//! The sources that go to the trash once nothing needs them any more, kept in `trash.json` over restarts.
//! It also has the last files that went, so clients can say so and take them off their playlists.

const std = @import("std");
const atomic_file = @import("atomic_file.zig");
const constants = @import("constants.zig");
const file_key = @import("file_key.zig");
const log = @import("log.zig");

const Trash = @This();
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// A source that waits. One that changed since isn't trashed.
pub const Item = struct {
    path: []const u8,
    tool: []const u8,
    size: u64,
    mtime_s: i64,
    /// The client whose render wanted it trashed.
    owner: u32,
};

/// A file that was trashed, or couldn't be. `n` only goes up.
pub const Past = struct {
    n: u64,
    path: []const u8,
    ok: bool,
    owner: u32,
};

const File = struct {
    version: u32 = constants.trash_version,
    items: []const Item = &.{},
    trashed: []const Past = &.{},
};

items: std.ArrayList(Item) = .empty,
trashed: std.ArrayList(Past) = .empty,
is_dirty: bool = false,

/// Frees everything.
pub fn deinit(trash: *Trash, gpa: Allocator) void {
    for (trash.items.items) |item| freeItem(gpa, item);
    for (trash.trashed.items) |past| gpa.free(past.path);
    trash.items.deinit(gpa);
    trash.trashed.deinit(gpa);
    trash.* = undefined;
}

/// Adds a copy of `item`, or puts it in the place of an older one of the same file.
pub fn add(trash: *Trash, gpa: Allocator, item: Item) Allocator.Error!void {
    const old = try trash.find(gpa, item.path);
    const path = try gpa.dupe(u8, item.path);
    errdefer gpa.free(path);
    const tool = try gpa.dupe(u8, item.tool);
    errdefer gpa.free(tool);
    try trash.items.ensureUnusedCapacity(gpa, 1);
    if (old) |index| trash.drop(gpa, index);
    var copy = item;
    copy.path = path;
    copy.tool = tool;
    trash.items.appendAssumeCapacity(copy);
    trash.is_dirty = true;
}

/// Index of the item for the file `path`, in any spelling.
pub fn find(trash: *const Trash, gpa: Allocator, path: []const u8) Allocator.Error!?usize {
    if (trash.items.items.len == 0) return null;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for (trash.items.items, 0..) |item, i| if (try file_key.same(arena.allocator(), item.path, path)) return i;
    return null;
}

/// Takes the item at `index` off the list, its file stays.
pub fn drop(trash: *Trash, gpa: Allocator, index: usize) void {
    freeItem(gpa, trash.items.orderedRemove(index));
    trash.is_dirty = true;
}

/// The file `path` isn't trashed after all.
pub fn keep(trash: *Trash, gpa: Allocator, path: []const u8) Allocator.Error!void {
    const index = try trash.find(gpa, path) orelse return;
    log.info("keeping {s}", .{path});
    trash.drop(gpa, index);
}

/// Remembers what became of `path`.
pub fn note(trash: *Trash, gpa: Allocator, path: []const u8, ok: bool, owner: u32) Allocator.Error!void {
    const copy = try gpa.dupe(u8, path);
    errdefer gpa.free(copy);
    try trash.trashed.ensureUnusedCapacity(gpa, 1);
    const n = if (trash.trashed.getLastOrNull()) |last| last.n + 1 else 1;
    trash.trashed.appendAssumeCapacity(.{ .n = n, .path = copy, .ok = ok, .owner = owner });
    while (trash.trashed.items.len > constants.trash_past_max) gpa.free(trash.trashed.orderedRemove(0).path);
    trash.is_dirty = true;
}

/// Writes `trash.json` if something changed.
pub fn save(trash: *Trash, gpa: Allocator, io: Io, dir: Io.Dir) void {
    if (!trash.is_dirty) return;
    trash.is_dirty = false;
    const text = std.json.Stringify.valueAlloc(gpa, File{ .items = trash.items.items, .trashed = trash.trashed.items }, .{}) catch |e| {
        return log.err("cannot render {s}: {t}", .{ constants.trash_name, e });
    };
    defer gpa.free(text);
    atomic_file.write(io, dir, constants.trash_name, text) catch |e| log.warn("could not write {s}: {t}", .{ constants.trash_name, e });
}

/// Reads `trash.json` into an empty list. With a broken one nothing is trashed.
pub fn load(trash: *Trash, gpa: Allocator, io: Io, dir: Io.Dir) void {
    trash.read(gpa, io, dir) catch |e| if (e != error.FileNotFound) log.warn("cannot use {s}: {t}", .{ constants.trash_name, e });
}

fn read(trash: *Trash, gpa: Allocator, io: Io, dir: Io.Dir) !void {
    const text = try dir.readFileAlloc(io, constants.trash_name, gpa, .limited(constants.trash_max_bytes));
    defer gpa.free(text);
    const parsed = try std.json.parseFromSlice(File, gpa, text, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    if (parsed.value.version != constants.trash_version) return error.UnsupportedVersion;
    for (parsed.value.items) |item| try trash.add(gpa, item);
    for (parsed.value.trashed) |past| {
        try trash.note(gpa, past.path, past.ok, past.owner);
        trash.trashed.items[trash.trashed.items.len - 1].n = past.n;
    }
    trash.is_dirty = false;
}

fn freeItem(gpa: Allocator, item: Item) void {
    gpa.free(item.path);
    gpa.free(item.tool);
}

test "a file waits once, survives a restart and can be kept" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var trash: Trash = .{};
    defer trash.deinit(gpa);
    try trash.add(gpa, .{ .path = "/v/a", .tool = "gio trash", .size = 1, .mtime_s = 2, .owner = 3 });
    try trash.add(gpa, .{ .path = "/v/b", .tool = "gio trash", .size = 1, .mtime_s = 2, .owner = 3 });
    try trash.add(gpa, .{ .path = "/v/x/../a", .tool = "trash", .size = 9, .mtime_s = 2, .owner = 4 });
    try std.testing.expectEqual(2, trash.items.items.len);
    try trash.note(gpa, "/v/c", true, 3);
    try trash.note(gpa, "/v/d", false, 3);
    trash.save(gpa, io, tmp.dir);

    var again: Trash = .{};
    defer again.deinit(gpa);
    again.load(gpa, io, tmp.dir);
    try std.testing.expect(!again.is_dirty);
    try std.testing.expectEqual(9, again.items.items[(try again.find(gpa, "/v/a")).?].size);
    try std.testing.expectEqual(2, again.trashed.items[1].n);
    try std.testing.expect(!again.trashed.items[1].ok);
    try again.keep(gpa, "/v/./a");
    try again.keep(gpa, "/v/nothing");
    try std.testing.expectEqual(1, again.items.items.len);
    try std.testing.expect(again.is_dirty);
}

test "only the last trashed files are remembered, and a broken file trashes nothing" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var trash: Trash = .{};
    defer trash.deinit(gpa);
    for (0..constants.trash_past_max + 3) |_| try trash.note(gpa, "/v/a", true, 1);
    try std.testing.expectEqual(constants.trash_past_max, trash.trashed.items.len);
    try std.testing.expectEqual(4, trash.trashed.items[0].n);
    var empty: Trash = .{};
    defer empty.deinit(gpa);
    empty.load(gpa, io, tmp.dir);
    for ([_][]const u8{ "{", "{\"version\":9,\"items\":[]}" }) |text| {
        try tmp.dir.writeFile(io, .{ .sub_path = constants.trash_name, .data = text });
        empty.load(gpa, io, tmp.dir);
    }
    try std.testing.expectEqual(0, empty.items.items.len);
}
