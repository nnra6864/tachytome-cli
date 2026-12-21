//! `daemon/jobs/<id>.json`, the live status of a job a device took: `state`, `device`,
//! `bytes`, `total`, `progress`, `error`, `log`.

const std = @import("std");
const atomic_file = @import("atomic_file.zig");
const constants = @import("constants.zig");
const Job = @import("Job.zig");
const log = @import("log.zig");
const Queue = @import("Queue.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Stringify = std.json.Stringify;

const name_max = 128;
const replacement = '?';

/// How far a file is.
pub const Moved = struct { bytes: u64, total: u64 };

/// What the file shows.
pub const Status = struct {
    state: Job.State,
    device: []const u8,
    /// While the input or the output moves.
    moved: ?Moved = null,
    progress: ?[]const u8 = null,
    error_text: ?[]const u8 = null,
    log: ?[]const u8 = null,
};

/// The JSON of a status file, caller frees. Text that is not UTF-8, like a cut stderr tail, gets `?` for
/// each bad byte, so it stays a JSON string.
pub fn render(gpa: Allocator, status: Status) ![]u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var aw: Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    var jw: Stringify = .{ .writer = &aw.writer };
    try jw.beginObject();
    try jw.objectField("state");
    try jw.write(@tagName(status.state));
    try jw.objectField("device");
    try jw.write(try validUtf8(a, status.device));
    if (status.moved) |moved| {
        try jw.objectField("bytes");
        try jw.write(moved.bytes);
        try jw.objectField("total");
        try jw.write(moved.total);
    }
    try jw.objectField("progress");
    try jw.write(try validOptional(a, status.progress));
    try jw.objectField("error");
    try jw.write(try validOptional(a, status.error_text));
    try jw.objectField("log");
    try jw.write(try validOptional(a, status.log));
    try jw.endObject();
    try aw.writer.writeByte('\n');
    return aw.toOwnedSlice();
}

/// Writes the status file of job `id` into `dir`, the `jobs` folder. A failure is logged.
pub fn write(io: Io, dir: Io.Dir, gpa: Allocator, id: []const u8, status: Status) void {
    var buf: [name_max]u8 = undefined;
    const name = fileName(&buf, id) orelse {
        log.warn("job {s}: id is not a file name, no status file", .{id});
        return;
    };
    const text = render(gpa, status) catch |e| {
        log.err("job {s}: cannot render its status: {t}", .{ id, e });
        return;
    };
    defer gpa.free(text);
    atomic_file.write(io, dir, name, text) catch |e| log.warn("could not write {s}: {t}", .{ name, e });
}

/// Deletes the status files of jobs that left the queue or wait again. Temp names are left alone.
pub fn sweep(io: Io, dir: Io.Dir, q: *const Queue) void {
    var it = dir.iterate();
    while (it.next(io) catch |e| {
        log.warn("cannot list {s}: {t}", .{ constants.jobs_dir_name, e });
        return;
    }) |entry| {
        if (entry.kind != .file) continue;
        const id = std.mem.cutSuffix(u8, entry.name, constants.job_file_ext) orelse continue;
        if (q.find(id)) |index| {
            if (q.jobs.items[index].state != .waiting) continue;
        }
        dir.deleteFile(io, entry.name) catch |e| switch (e) {
            error.FileNotFound => {},
            else => log.warn("cannot delete {s}: {t}", .{ entry.name, e }),
        };
    }
}

/// `<id>.json` in `buf`, null when `id` could name another folder or is not a plain name.
pub fn fileName(buf: []u8, id: []const u8) ?[]const u8 {
    if (id.len == 0) return null;
    for (id) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return null;
    }
    return std.fmt.bufPrint(buf, "{s}{s}", .{ id, constants.job_file_ext }) catch null;
}

/// `text`, or a copy with `?` for every byte that is not part of valid UTF-8.
pub fn validUtf8(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    if (std.unicode.utf8ValidateSlice(text)) return text;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 0;
        if (len == 0 or i + len > text.len or !std.unicode.utf8ValidateSlice(text[i..][0..len])) {
            try out.append(arena, replacement);
            i += 1;
            continue;
        }
        try out.appendSlice(arena, text[i..][0..len]);
        i += len;
    }
    return out.items;
}

fn validOptional(arena: Allocator, text: ?[]const u8) Allocator.Error!?[]const u8 {
    return if (text) |t| try validUtf8(arena, t) else null;
}

test "a status renders the documented fields" {
    const gpa = std.testing.allocator;
    const running = try render(gpa, .{ .state = .rendering, .device = "local", .progress = "frame=1\nprogress=continue\n" });
    defer gpa.free(running);
    try std.testing.expectEqualStrings("{\"state\":\"rendering\",\"device\":\"local\",\"progress\":\"frame=1\\nprogress=continue\\n\",\"error\":null,\"log\":null}\n", running);
    const moving = try render(gpa, .{ .state = .uploading, .device = "phone", .moved = .{ .bytes = 1, .total = 5 } });
    defer gpa.free(moving);
    try std.testing.expectEqualStrings("{\"state\":\"uploading\",\"device\":\"phone\",\"bytes\":1,\"total\":5,\"progress\":null,\"error\":null,\"log\":null}\n", moving);
    const failed = try render(gpa, .{ .state = .failed, .device = "local", .error_text = "ffmpeg", .log = "bad \"x\"" });
    defer gpa.free(failed);
    try std.testing.expectEqualStrings("{\"state\":\"failed\",\"device\":\"local\",\"progress\":null,\"error\":\"ffmpeg\",\"log\":\"bad \\\"x\\\"\"}\n", failed);
}

test "bytes that are not UTF-8 become question marks and good text stays" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("caf\xc3\xa9", try validUtf8(a, "caf\xc3\xa9"));
    try std.testing.expectEqualStrings("?\xc3\xa9 ? x??", try validUtf8(a, "\xa9\xc3\xa9 \xff x\xe2\x82"));
    const gpa = std.testing.allocator;
    const text = try render(gpa, .{ .state = .failed, .device = "local", .log = "\x82tail" });
    defer gpa.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"log\":\"?tail\"") != null);
}

test "only plain ids name a file" {
    var buf: [name_max]u8 = undefined;
    try std.testing.expectEqualStrings("0f8c-41_a.json", fileName(&buf, "0f8c-41_a").?);
    try std.testing.expect(fileName(&buf, "") == null);
    try std.testing.expect(fileName(&buf, "../x") == null);
    try std.testing.expect(fileName(&buf, "a/b") == null);
    try std.testing.expect(fileName(&buf, "a.b") == null);
    const long: [name_max]u8 = @splat('a');
    try std.testing.expect(fileName(&buf, &long) == null);
}

test "sweep keeps the files of jobs that run or ended and deletes the rest" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var q = try Queue.parse(gpa,
        \\{"version":1,"jobs":[
        \\{"id":"run","owner":1,"args":[],"input":{"path":"p"},"temp":"t","state":"rendering"},
        \\{"id":"fail","owner":1,"args":[],"input":{"path":"p"},"temp":"t","state":"failed"},
        \\{"id":"wait","owner":1,"args":[],"input":{"path":"p"},"temp":"t","state":"waiting"}]}
    );
    defer q.deinit(gpa);
    for ([_][]const u8{ "run.json", "fail.json", "wait.json", "gone.json", "0a1b2c3d" }) |name| {
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "{}" });
    }
    sweep(io, tmp.dir, &q);
    _ = try tmp.dir.statFile(io, "run.json", .{});
    _ = try tmp.dir.statFile(io, "fail.json", .{});
    _ = try tmp.dir.statFile(io, "0a1b2c3d", .{});
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "wait.json", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "gone.json", .{}));
}
