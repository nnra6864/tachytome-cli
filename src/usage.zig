//! Who still needs a file that should go to the trash: jobs, also ones being made, players that show it, and renders mpv does itself.
//! Whatever can't be read counts as needing it.

const std = @import("std");
const constants = @import("constants.zig");
const fields = @import("fields.zig");
const file_key = @import("file_key.zig");
const Finish = @import("Finish.zig");
const Hub = @import("Hub.zig");
const Queue = @import("Queue.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Value = std.json.Value;

/// Whether anything needs the file with `key`. `state_dir` is Tachytome's, `clients_dir` the one of client files.
pub fn isNeeded(arena: Allocator, io: Io, hub: *const Hub, state_dir: Io.Dir, clients_dir: Io.Dir, key: []const u8) !bool {
    if (try byJob(arena, &hub.queue, key)) return true;
    if (hub.engine) |engine| if (engine.reads(key)) return true;
    for (hub.clients.alive.items) |client| if (try byClient(arena, io, clients_dir, client, key)) return true;
    return byPlayerQueue(arena, io, state_dir, key);
}

/// A failed job may be tried again. One that writes the file trashes it itself before that.
fn byJob(arena: Allocator, q: *const Queue, key: []const u8) Allocator.Error!bool {
    for (q.jobs.items) |*job| {
        if (job.finished != null) continue;
        if (job.state != .failed and isKey(job.writes, key)) return true;
        if (job.state == .done) continue;
        if (isKey(job.reads, key)) return true;
        const text = job.finish orelse continue;
        var diag: fields.Diagnostic = .{};
        const finish = Finish.parse(arena, text, &diag) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return true,
        };
        if (try finish.reads(arena, key)) return true;
    }
    return false;
}

fn isKey(path: ?[]const u8, key: []const u8) bool {
    return if (path) |p| std.mem.eql(u8, p, key) else false;
}

/// The client file lists the keys of what it uses. One of an older Tachytome doesn't.
fn byClient(arena: Allocator, io: Io, dir: Io.Dir, client: u32, key: []const u8) Allocator.Error!bool {
    var name_buf: [16]u8 = undefined;
    const name = std.fmt.bufPrint(&name_buf, "{d}", .{client}) catch unreachable; // a u32 has 10 digits
    const text = dir.readFileAlloc(io, name, arena, .limited(constants.client_max_bytes)) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => return false,
        else => return true,
    };
    const value = try parse(arena, text) orelse return true;
    const uses = field(value, "uses") orelse return true;
    for (items(uses) orelse return true) |item| {
        if (item != .string or std.mem.eql(u8, item.string, key)) return true;
    }
    return false;
}

/// `queue-<pid>.json` of an mpv, also of one that crashed, which the next one offers to recover.
fn byPlayerQueue(arena: Allocator, io: Io, state_dir: Io.Dir, key: []const u8) !bool {
    // A handle of its own, listing moves the position of the other one.
    var dir = try state_dir.openDir(io, ".", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (!std.mem.startsWith(u8, entry.name, constants.mpv_queue_prefix) or !std.mem.endsWith(u8, entry.name, constants.mpv_queue_ext)) continue;
        const text = dir.readFileAlloc(io, entry.name, arena, .limited(constants.queue_max_bytes)) catch |e| switch (e) {
            error.FileNotFound => continue,
            else => return true,
        };
        const value = try parse(arena, text) orelse return true;
        const list = items(field(value, "items") orelse return true) orelse return true;
        for (list) |item| if (try byItem(arena, item, key)) return true;
    }
    return false;
}

fn byItem(arena: Allocator, item: Value, key: []const u8) Allocator.Error!bool {
    const settings = field(item, "settings") orelse item;
    const input = field(settings, "input_file") orelse return true;
    if (try isFile(arena, input, key)) return true;
    const joined = field(settings, "joined") orelse return false;
    for (items(joined) orelse return true) |clip| if (try isFile(arena, field(clip, "path") orelse return true, key)) return true;
    return false;
}

fn isFile(arena: Allocator, path: Value, key: []const u8) Allocator.Error!bool {
    if (path != .string) return true;
    // Nobody knows which folder a relative one starts at.
    if (!file_key.isAbsolute(path.string) and !file_key.isUrl(path.string)) return true;
    return std.mem.eql(u8, try file_key.of(arena, path.string), key);
}

fn parse(arena: Allocator, text: []const u8) Allocator.Error!?Value {
    return std.json.parseFromSliceLeaky(Value, arena, text, fields.parse_options) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
}

fn field(value: Value, name: []const u8) ?Value {
    return if (value == .object) fields.optional(value.object, name) else null;
}

/// An empty object is an empty list too, Lua can't tell them apart.
fn items(value: Value) ?[]const Value {
    return switch (value) {
        .array => |array| array.items,
        .object => |object| if (object.count() == 0) &.{} else null,
        else => null,
    };
}

const Rig = struct {
    hub: Hub,
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,

    fn init() Rig {
        const gpa = std.testing.allocator;
        return .{ .hub = Hub.init(gpa, false), .tmp = std.testing.tmpDir(.{}), .arena = .init(gpa) };
    }

    fn deinit(rig: *Rig) void {
        rig.arena.deinit();
        rig.tmp.cleanup();
        rig.hub.deinit();
    }

    fn needs(rig: *Rig, key: []const u8) !bool {
        return isNeeded(rig.arena.allocator(), std.testing.io, &rig.hub, rig.tmp.dir, rig.tmp.dir, key);
    }

    fn write(rig: *Rig, name: []const u8, text: []const u8) !void {
        try rig.tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = text });
    }
};

test "a job needs its sources until it's done, also a failed one, and what it's about to replace" {
    var rig = Rig.init();
    defer rig.deinit();
    try rig.hub.handleText(
        \\{"type":"submit","version":1,"client":7,"id":"a","owner":7,"args":[],"input":{"path":"/tmp/list"},"temp":"/o/t","reads":"/tmp/list","writes":"/o/out",
        \\"finish":{"output":"/o/out","sources":[{"path":"/v/one"},{"path":"/v/two"}]}}
    );
    const job = &rig.hub.queue.jobs.items[0];
    for ([_][]const u8{ "/tmp/list", "/v/two", "/o/out" }) |key| try std.testing.expect(try rig.needs(key));
    try std.testing.expect(!try rig.needs("/v/three"));
    job.state = .failed;
    try std.testing.expect(try rig.needs("/v/one") and !try rig.needs("/o/out"));
    job.state = .done;
    try std.testing.expect(!try rig.needs("/v/one") and try rig.needs("/o/out"));
    job.finished = .{ .output_size = 1, .render_s = 1 };
    try std.testing.expect(!try rig.needs("/o/out"));
}

test "a player needs what it says it uses, one that doesn't say needs everything" {
    var rig = Rig.init();
    defer rig.deinit();
    try rig.hub.clients.alive.append(std.testing.allocator, 42);
    try std.testing.expect(!try rig.needs("/v/a"));
    try rig.write("42", "{\"uses\":[\"/v/a\"]}");
    try std.testing.expect(try rig.needs("/v/a") and !try rig.needs("/v/b"));
    try rig.write("42", "{\"uses\":{}}");
    try std.testing.expect(!try rig.needs("/v/a"));
    for ([_][]const u8{ "1700000000", "", "{\"uses\":5}", "{\"uses\":[5]}" }) |text| {
        try rig.write("42", text);
        try std.testing.expect(try rig.needs("/v/a"));
    }
}

test "the queue of an mpv needs its sources, also a join's, one that can't be read needs everything" {
    var rig = Rig.init();
    defer rig.deinit();
    try rig.write("queue.json", "not one of them");
    try rig.write("queue-5.json", "{\"owner_pid\":5,\"items\":[]}");
    try std.testing.expect(!try rig.needs("/v/a"));
    try rig.write("queue-5.json",
        \\{"items":[{"settings":{"input_file":"/v/x/../a"}},{"input_file":"https://x/v"},{"settings":{"input_file":"/j/list","joined":[{"path":"/v/one"}]}}]}
    );
    try std.testing.expect(try rig.needs("/v/a") and try rig.needs("/v/one") and !try rig.needs("/v/b"));
    for ([_][]const u8{ "{\"items\":[{\"settings\":{\"input_file\":\"a.mkv\"}}]}", "{", "[]" }) |text| {
        try rig.write("queue-5.json", text);
        try std.testing.expect(try rig.needs("/v/b"));
    }
}
