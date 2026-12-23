//! `daemon/in/`, where Tachytome drops requests. Files are handled in name order, and deleted once the queue is saved.

const std = @import("std");
const atomic_file = @import("atomic_file.zig");
const constants = @import("constants.zig");
const fields = @import("fields.zig");
const Hub = @import("Hub.zig");
const log = @import("log.zig");
const pausing = @import("pausing.zig");
const request = @import("request.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Handles every request file in `dir` (opened with `.iterate`) in byte-wise name order and returns their names.
/// Save the queue, then `delete` them: after a crash in between they are handled again, which changes nothing, the
/// other way around a render would be lost. A file that cannot be read or parsed is logged with the reason and
/// returned too. Names not ending in `.json` are temp names being written and are left alone.
pub fn handle(io: Io, dir: Io.Dir, gpa: Allocator, hub: *Hub) Names {
    const names = collect(io, dir, gpa) catch |e| {
        log.warn("cannot list {s}: {t}", .{ constants.in_dir_name, e });
        return .{};
    };
    for (names.items) |name| handleFile(io, dir, gpa, hub, name);
    return names;
}

/// Deletes the handled requests `names` from `dir`.
pub fn delete(io: Io, dir: Io.Dir, names: Names) void {
    for (names.items) |name| {
        dir.deleteFile(io, name) catch |e| switch (e) {
            error.FileNotFound => {},
            else => log.warn("cannot delete {s}: {t}", .{ name, e }),
        };
    }
}

/// A list of names that frees them with `deinit`.
pub const Names = struct {
    items: [][]u8 = &.{},

    /// Frees the names and the list.
    pub fn deinit(names: *Names, gpa: Allocator) void {
        for (names.items) |name| gpa.free(name);
        gpa.free(names.items);
        names.* = undefined;
    }
};

/// The request file names in `dir`, sorted bytewise.
pub fn collect(io: Io, dir: Io.Dir, gpa: Allocator) !Names {
    var list: std.ArrayList([]u8) = .empty;
    errdefer {
        for (list.items) |name| gpa.free(name);
        list.deinit(gpa);
    }
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !isRequestName(entry.name)) continue;
        const copy = try gpa.dupe(u8, entry.name);
        errdefer gpa.free(copy);
        try list.append(gpa, copy);
    }
    std.mem.sort([]u8, list.items, {}, nameLessThan);
    return .{ .items = try list.toOwnedSlice(gpa) };
}

/// True for names that are finished requests.
pub fn isRequestName(name: []const u8) bool {
    return std.mem.endsWith(u8, name, constants.request_ext);
}

/// Name of the request file a process writes, sorted by time first.
pub fn requestName(buf: []u8, unix_ms: i64, pid: u32, n: u32) ![]const u8 {
    return std.fmt.bufPrint(buf, "{d}-{d}-{d}{s}", .{ unix_ms, pid, n, constants.request_ext });
}

/// Asks a running daemon to stop exiting when idle.
pub fn writeStay(io: Io, dir: Io.Dir, unix_ms: i64, pid: u32) !void {
    var name_buf: [64]u8 = undefined;
    var body_buf: [96]u8 = undefined;
    const body = try std.fmt.bufPrint(&body_buf, "{{\"type\":\"stay\",\"version\":{d},\"client\":{d}}}\n", .{ constants.request_version, pid });
    try atomic_file.write(io, dir, try requestName(&name_buf, unix_ms, pid, 0), body);
}

/// Asks the running daemon `daemon_pid` to stop.
pub fn writeStop(io: Io, dir: Io.Dir, unix_ms: i64, pid: u32, daemon_pid: u32) !void {
    var name_buf: [64]u8 = undefined;
    var body_buf: [96]u8 = undefined;
    const body = try std.fmt.bufPrint(&body_buf, "{{\"type\":\"stop\",\"version\":{d},\"client\":{d},\"pid\":{d}}}\n", .{ constants.request_version, pid, daemon_pid });
    try atomic_file.write(io, dir, try requestName(&name_buf, unix_ms, pid, 0), body);
}

/// Asks a running daemon to open a pairing window.
pub fn writePairCode(io: Io, dir: Io.Dir, unix_ms: i64, pid: u32) !void {
    var name_buf: [64]u8 = undefined;
    var body_buf: [96]u8 = undefined;
    const body = try std.fmt.bufPrint(&body_buf, "{{\"type\":\"pair_code\",\"version\":{d},\"client\":{d}}}\n", .{ constants.request_version, pid });
    try atomic_file.write(io, dir, try requestName(&name_buf, unix_ms, pid, 0), body);
}

/// Answers the pairing request `id` in a running daemon.
pub fn writeAskAnswer(io: Io, dir: Io.Dir, unix_ms: i64, pid: u32, id: []const u8, yes: bool) !void {
    var name_buf: [64]u8 = undefined;
    var body_buf: [128]u8 = undefined;
    const body = try std.fmt.bufPrint(&body_buf, "{{\"type\":\"ask_answer\",\"version\":{d},\"client\":{d},\"id\":\"{s}\",\"yes\":{}}}\n", .{ constants.request_version, pid, id, yes });
    try atomic_file.write(io, dir, try requestName(&name_buf, unix_ms, pid, 0), body);
}

/// Sends a running daemon `message`, a struct with the `type` and fields of a request.
pub fn write(io: Io, gpa: Allocator, dir: Io.Dir, unix_ms: i64, pid: u32, message: anytype) !void {
    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var jw: std.json.Stringify = .{ .writer = &aw.writer };
    try jw.beginObject();
    try jw.objectField("version");
    try jw.write(constants.request_version);
    try jw.objectField("client");
    try jw.write(pid);
    inline for (comptime std.meta.fieldNames(@TypeOf(message))) |name| {
        try jw.objectField(name);
        try jw.write(@field(message, name));
    }
    try jw.endObject();
    // Two of one command can come in the same millisecond.
    var salt: [1]u8 = undefined;
    io.random(&salt);
    var name_buf: [64]u8 = undefined;
    try atomic_file.write(io, dir, try requestName(&name_buf, unix_ms, pid, salt[0]), aw.written());
}

/// Asks a running daemon to turn remote on or off.
pub fn writeRemote(io: Io, dir: Io.Dir, unix_ms: i64, pid: u32, on: bool) !void {
    var name_buf: [64]u8 = undefined;
    var body_buf: [96]u8 = undefined;
    const body = try std.fmt.bufPrint(&body_buf, "{{\"type\":\"remote\",\"version\":{d},\"client\":{d},\"on\":{}}}\n", .{ constants.request_version, pid, on });
    try atomic_file.write(io, dir, try requestName(&name_buf, unix_ms, pid, 0), body);
}

/// Asks a running daemon to pause this machine or to go on.
pub fn writePause(io: Io, dir: Io.Dir, unix_ms: i64, pid: u32, mode: pausing.Mode) !void {
    const wish = switch (mode) {
        .off => "machine_resume\"",
        .when_done => "machine_pause\",\"when_done\":true",
        .on => "machine_pause\",\"when_done\":false",
    };
    var name_buf: [64]u8 = undefined;
    var body_buf: [128]u8 = undefined;
    const body = try std.fmt.bufPrint(&body_buf, "{{\"type\":\"{s},\"version\":{d},\"client\":{d}}}\n", .{ wish, constants.request_version, pid });
    try atomic_file.write(io, dir, try requestName(&name_buf, unix_ms, pid, 0), body);
}

fn nameLessThan(_: void, a: []u8, b: []u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn handleFile(io: Io, dir: Io.Dir, gpa: Allocator, hub: *Hub, name: []const u8) void {
    const bytes = dir.readFileAlloc(io, name, gpa, .limited(constants.request_max_bytes)) catch |e| {
        log.warn("{s}: cannot read, {t}, deleted", .{ name, e });
        return;
    };
    defer gpa.free(bytes);
    var diag: fields.Diagnostic = .{};
    var req = request.parse(gpa, bytes, &diag) catch |e| {
        log.warn("{s}: refused, {t} {s}, deleted", .{ name, e, diag.field });
        return;
    };
    defer req.deinit();
    hub.handle(&req) catch |e| log.err("{s}: {t}, request lost", .{ name, e });
}

/// `handle` and `delete` without a queue to save, for tests.
fn drain(io: Io, dir: Io.Dir, gpa: Allocator, hub: *Hub) void {
    var names = handle(io, dir, gpa, hub);
    defer names.deinit(gpa);
    delete(io, dir, names);
}

fn writeFile(dir: Io.Dir, io: Io, name: []const u8, text: []const u8) !void {
    try dir.writeFile(io, .{ .sub_path = name, .data = text });
}

const submit_head = "{\"type\":\"submit\",\"version\":1,\"client\":1,\"owner\":1,\"args\":[],\"input\":{\"path\":\"p\"},\"temp\":\"t\",\"id\":\"";

test "requests are handled in name order and the files are deleted" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeFile(tmp.dir, io, "0003-1-0.json", submit_head ++ "c\"}");
    try writeFile(tmp.dir, io, "0001-1-0.json", submit_head ++ "a\"}");
    try writeFile(tmp.dir, io, "0002-1-0.json", submit_head ++ "b\"}");
    var hub = Hub.init(gpa, false);
    defer hub.deinit();
    drain(io, tmp.dir, gpa, &hub);
    try std.testing.expectEqual(@as(usize, 3), hub.queue.jobs.items.len);
    try std.testing.expectEqualStrings("a", hub.queue.jobs.items[0].id);
    try std.testing.expectEqualStrings("b", hub.queue.jobs.items[1].id);
    try std.testing.expectEqualStrings("c", hub.queue.jobs.items[2].id);
    var names = try collect(io, tmp.dir, gpa);
    defer names.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), names.items.len);
}

test "a request stays until the queue is saved, and handling it again after a crash changes nothing" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeFile(tmp.dir, io, "1-1-0.json", submit_head ++ "a\"}");
    try writeFile(tmp.dir, io, "2-1-0.json", submit_head ++ "b\"}");
    try writeFile(tmp.dir, io, "3-1-0.json", "{\"type\":\"cancel\",\"version\":1,\"client\":1,\"id\":\"b\"}");
    var hub = Hub.init(gpa, false);
    defer hub.deinit();
    for (0..2) |_| {
        var names = handle(io, tmp.dir, gpa, &hub);
        defer names.deinit(gpa);
        try std.testing.expectEqual(3, names.items.len);
        try std.testing.expectEqual(1, hub.queue.jobs.items.len);
        try std.testing.expectEqualStrings("a", hub.queue.jobs.items[0].id);
        for (names.items) |name| _ = try tmp.dir.statFile(io, name, .{});
    }
    drain(io, tmp.dir, gpa, &hub);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "1-1-0.json", .{}));
}

test "names sort bytewise" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    for ([_][]const u8{ "b.json", "B.json", "a.json", "10-1-0.json", "9-1-0.json" }) |name| try writeFile(tmp.dir, io, name, "{}");
    var names = try collect(io, tmp.dir, gpa);
    defer names.deinit(gpa);
    const expected = [_][]const u8{ "10-1-0.json", "9-1-0.json", "B.json", "a.json", "b.json" };
    try std.testing.expectEqual(expected.len, names.items.len);
    for (expected, names.items) |want, got| try std.testing.expectEqualStrings(want, got);
}

test "temp names and other files are never read or deleted" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeFile(tmp.dir, io, "0001-1-0.json.tmp", submit_head ++ "a\"}");
    try writeFile(tmp.dir, io, "9f8e7d6c5b4a3210", submit_head ++ "b\"}");
    try writeFile(tmp.dir, io, "notes.txt", "x");
    var hub = Hub.init(gpa, false);
    defer hub.deinit();
    drain(io, tmp.dir, gpa, &hub);
    try std.testing.expect(hub.queue.isEmpty());
    for ([_][]const u8{ "0001-1-0.json.tmp", "9f8e7d6c5b4a3210", "notes.txt" }) |name| _ = try tmp.dir.statFile(io, name, .{});
}

test "a bad request is skipped and deleted, the good ones around it still run" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeFile(tmp.dir, io, "1.json", submit_head ++ "a\"}");
    try writeFile(tmp.dir, io, "2.json", "not json");
    try writeFile(tmp.dir, io, "3.json", "{\"type\":\"teleport\",\"version\":1,\"client\":1}");
    try writeFile(tmp.dir, io, "4.json", "{\"type\":\"stay\",\"version\":9,\"client\":1}");
    try writeFile(tmp.dir, io, "5.json", "{\"type\":\"cancel\",\"version\":1,\"client\":1}");
    try writeFile(tmp.dir, io, "6.json", submit_head ++ "b\"}");
    var hub = Hub.init(gpa, true);
    defer hub.deinit();
    drain(io, tmp.dir, gpa, &hub);
    try std.testing.expectEqual(@as(usize, 2), hub.queue.jobs.items.len);
    try std.testing.expect(hub.idle.enabled);
    var names = try collect(io, tmp.dir, gpa);
    defer names.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), names.items.len);
}

test "an oversized request is deleted unread" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const big = try gpa.alloc(u8, constants.request_max_bytes + 1);
    defer gpa.free(big);
    @memset(big, ' ');
    try writeFile(tmp.dir, io, "1.json", big);
    var hub = Hub.init(gpa, false);
    defer hub.deinit();
    drain(io, tmp.dir, gpa, &hub);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "1.json", .{}));
}

test "writeStay writes a request the daemon understands" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeStay(io, tmp.dir, 1_700_000_000_123, 4321);
    var names = try collect(io, tmp.dir, gpa);
    defer names.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), names.items.len);
    try std.testing.expectEqualStrings("1700000000123-4321-0.json", names.items[0]);
    var hub = Hub.init(gpa, true);
    defer hub.deinit();
    drain(io, tmp.dir, gpa, &hub);
    try std.testing.expect(!hub.idle.enabled);
}

test "writePause writes requests the daemon understands" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var hub = Hub.init(gpa, false);
    defer hub.deinit();
    for ([_]pausing.Mode{ .when_done, .on, .off, .on }) |mode| {
        try writePause(io, tmp.dir, 1_700_000_000_123, 4321, mode);
        drain(io, tmp.dir, gpa, &hub);
        try std.testing.expectEqual(mode, hub.pause);
    }
}

test "writePairCode writes a request that parses" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writePairCode(io, tmp.dir, 1_700_000_000_123, 4321);
    var names = try collect(io, tmp.dir, gpa);
    defer names.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), names.items.len);
    const bytes = try tmp.dir.readFileAlloc(io, names.items[0], gpa, .limited(1024));
    defer gpa.free(bytes);
    var diag: fields.Diagnostic = .{};
    var req = try request.parse(gpa, bytes, &diag);
    defer req.deinit();
    try std.testing.expectEqual(request.Type.pair_code, std.meta.activeTag(req.body));
}
