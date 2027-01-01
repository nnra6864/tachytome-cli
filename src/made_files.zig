//! Files the engine joined or downloaded for renders. One goes once nothing needs it: no job, and no player that is open.

const std = @import("std");
const constants = @import("constants.zig");
const file_key = @import("file_key.zig");
const Hub = @import("Hub.zig");
const log = @import("log.zig");
const usage = @import("usage.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

/// The folders it looks at.
pub const Dirs = struct {
    state: Io.Dir,
    clients: Io.Dir,
    daemon: Io.Dir,
};

/// Deletes what nobody needs in the folder `name` of `daemon`, which is at `daemon_path`, each with its `.json`.
pub fn sweep(gpa: Allocator, io: Io, hub: *const Hub, dirs: Dirs, daemon_path: []const u8, name: []const u8) void {
    trySweep(gpa, io, hub, dirs, daemon_path, name) catch |e| log.warn("cannot clean {s}: {t}", .{ name, e });
}

fn trySweep(gpa: Allocator, io: Io, hub: *const Hub, dirs: Dirs, daemon_path: []const u8, name: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try dirs.daemon.openDir(io, name, .{ .iterate = true });
    defer dir.close(io);
    const now_s = Io.Clock.real.now(io).toSeconds();
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const info = dir.statFile(io, entry.name, .{}) catch continue;
        // Whoever asked for it still has to open it.
        if (now_s - info.mtime.toSeconds() < constants.made_keep_s) continue;
        const about = std.mem.cutSuffix(u8, entry.name, constants.request_ext) orelse entry.name;
        const key = try file_key.of(arena, try Io.Dir.path.join(arena, &.{ daemon_path, name, about }));
        if (try usage.isNeeded(arena, io, hub, dirs.state, dirs.clients, key)) continue;
        log.info("deleting {s}/{s}, nothing needs it", .{ name, entry.name });
        dir.deleteFile(io, entry.name) catch |e| log.warn("cannot delete it: {t}", .{e});
    }
}

test "a file stays while it's new or a player has it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var daemon = std.testing.tmpDir(.{});
    defer daemon.cleanup();
    try daemon.dir.createDirPath(io, "joins");
    var joins = try daemon.dir.openDir(io, "joins", .{});
    defer joins.close(io);
    var clients = std.testing.tmpDir(.{});
    defer clients.cleanup();
    var hub = Hub.init(gpa, false);
    defer hub.deinit();
    const path = try daemon.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(path);
    const old: Io.Timestamp = .fromNanoseconds(1_000_000_000);
    for ([_][]const u8{ "new.mkv", "played.mkv", "old.mkv", "old.mkv.json" }, 0..) |name, i| {
        const file = try joins.createFile(io, name, .{});
        defer file.close(io);
        if (i > 0) try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = old } });
    }
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const played = try file_key.of(a, try Io.Dir.path.join(a, &.{ path, "joins", "played.mkv" }));
    try clients.dir.writeFile(io, .{ .sub_path = "7", .data = try std.json.Stringify.valueAlloc(a, .{ .uses = .{played} }, .{}) });
    try hub.clients.alive.append(gpa, 7);
    var state = std.testing.tmpDir(.{});
    defer state.cleanup();
    sweep(gpa, io, &hub, .{ .state = state.dir, .clients = clients.dir, .daemon = daemon.dir }, path, "joins");
    for ([_][]const u8{ "new.mkv", "played.mkv" }) |name| _ = try joins.statFile(io, name, .{});
    for ([_][]const u8{ "old.mkv", "old.mkv.json" }) |name| try std.testing.expectError(error.FileNotFound, joins.statFile(io, name, .{}));
}
