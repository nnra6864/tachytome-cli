//! One render as Tachytome queued it, plus the state the daemon keeps for it.
//! `settings` and `needs` are opaque JSON text, written back as they came.

const std = @import("std");
const constants = @import("constants.zig");
const fields = @import("fields.zig");
const Finish = @import("Finish.zig");
const test_util = @import("test_util.zig");
const wire = @import("wire.zig");

const Job = @This();
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;
const Stringify = std.json.Stringify;

/// Where a job is in its life, the names are the ones in `queue.json`.
pub const State = enum { waiting, cutting, uploading, rendering, paused, downloading, done, failed };

/// A URL input. The headers are kept in memory only, `had_headers` is what survives a restart.
pub const Url = struct {
    url: []const u8,
    headers: []const []const u8,
    had_headers: bool,
};

/// What the render reads.
pub const Input = union(enum) {
    path: []const u8,
    url: Url,
};

/// A smaller input of just the cut, made by a client.
pub const Cut = struct {
    path: []const u8,
    /// False while the client still writes it.
    ready: bool,
};

/// What the daemon did with a render, for its owner to show.
pub const Finished = struct {
    output_size: u64,
    /// How long it rendered.
    render_s: f64,
};

id: []const u8,
owner: u32,
args: []const []const u8,
input: Input,
temp: []const u8,
needs: ?[]const u8,
device: ?[]const u8,
settings: ?[]const u8,
/// The file it reads and the one its finished output replaces, only compared with those of other jobs.
reads: ?[]const u8 = null,
writes: ?[]const u8 = null,
/// JSON text `Finish.parse` can read, what the daemon does once it's done. Null leaves that to a client.
finish: ?[]const u8 = null,
finished: ?Finished = null,
/// The host it came from, on a farm. Never in `queue.json`.
guest_of: ?[]const u8 = null,
/// Ids of that host and the farms it came through before, the first is where it was queued.
via: []const []const u8 = &.{},
/// The extension of the cut a device gets instead of the whole input. Null when there can't be one.
cut_ext: ?[]const u8 = null,
cut: ?Cut = null,
state: State = .waiting,
/// Pid of the client that keeps it from starting while it edits it.
held_by: ?u32 = null,
claimed: ?u32 = null,
running_on: ?[]const u8 = null,
/// Pid of the ffmpeg rendering it here, so a restart can find one that outlived the daemon.
pid: ?u32 = null,
error_text: ?[]const u8 = null,
/// Since when the device it is on, or every device that could take it, is out of reach. Not saved.
out_of_reach_ms: ?i64 = null,
/// When it started and stopped rendering. Not saved.
started_ms: ?i64 = null,
ended_ms: ?i64 = null,
/// It's in the stats, its output only has to move again. Not saved.
is_counted: bool = false,
memory: ArenaAllocator.State = .init,

/// Reads the Job fields of a request. Everything points into `arena`, such a job is never passed to `deinit`.
pub fn fromObject(arena: Allocator, obj: ObjectMap, diag: *fields.Diagnostic) fields.Error!Job {
    return .{
        .id = try fields.string(obj, "id", diag),
        .owner = try fields.int(u32, obj, "owner", diag),
        .args = try readArgs(arena, obj, diag),
        .input = try readInput(arena, obj, diag),
        .temp = try fields.string(obj, "temp", diag),
        .needs = try readRaw(arena, obj, "needs"),
        .device = try fields.optionalString(obj, "device", diag),
        .settings = try readRaw(arena, obj, "settings"),
        .reads = try fields.optionalString(obj, "reads", diag),
        .writes = try fields.optionalString(obj, "writes", diag),
        .cut_ext = try readCutExt(obj, diag),
        .finish = try readFinish(arena, obj, diag),
    };
}

fn readCutExt(obj: ObjectMap, diag: *fields.Diagnostic) fields.Error!?[]const u8 {
    const ext = try fields.optionalString(obj, "cut_ext", diag) orelse return null;
    return if (wire.validExtension(ext)) ext else fields.fail(diag, "cut_ext", error.WrongType);
}

/// The `finish` of a request as text. One that can't be used is refused here, so it never fails later.
pub fn readFinish(arena: Allocator, obj: ObjectMap, diag: *fields.Diagnostic) fields.Error!?[]const u8 {
    const text = try readRaw(arena, obj, "finish") orelse return null;
    _ = try Finish.parse(arena, text, diag);
    return text;
}

/// Reads a job as `write` saved it. Everything points into `arena`, such a job is never passed to `deinit`.
pub fn fromSaved(arena: Allocator, obj: ObjectMap, diag: *fields.Diagnostic) fields.Error!Job {
    var job = try fromObject(arena, obj, diag);
    const state_text = try fields.string(obj, "state", diag);
    job.state = std.meta.stringToEnum(State, state_text) orelse return fields.fail(diag, "state", error.WrongType);
    // Older versions saved only `held`, nobody could release that one any more.
    job.held_by = try fields.optionalInt(u32, obj, "held_by", diag);
    job.claimed = try fields.optionalInt(u32, obj, "claimed", diag);
    job.running_on = try fields.optionalString(obj, "running_on", diag);
    job.pid = try fields.optionalInt(u32, obj, "pid", diag);
    job.error_text = try fields.optionalString(obj, "error", diag);
    if (fields.optional(obj, "cut") != null) {
        const cut = try fields.object(obj, "cut", diag);
        job.cut = .{ .path = try fields.string(cut, "path", diag), .ready = try fields.boolean(cut, "ready", diag) };
    }
    if (fields.optional(obj, "finished") != null) {
        const finished = try fields.object(obj, "finished", diag);
        job.finished = .{
            .output_size = try fields.int(u64, finished, "output_size", diag),
            .render_s = try fields.optionalNumber(finished, "render_s", diag) orelse 0,
        };
    }
    if (job.input == .url) {
        const input_obj = try fields.object(obj, "input", diag);
        job.input.url.had_headers = try fields.optionalBoolean(input_obj, "had_headers", diag) orelse false;
    }
    return job;
}

/// A copy that owns its memory, free it with `deinit`.
pub fn clone(src: *const Job, gpa: Allocator) Allocator.Error!Job {
    var arena = ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    var job = src.*;
    job.id = try a.dupe(u8, src.id);
    job.args = try dupeStrings(a, src.args);
    job.input = switch (src.input) {
        .path => |path| .{ .path = try a.dupe(u8, path) },
        .url => |url| .{ .url = .{
            .url = try a.dupe(u8, url.url),
            .headers = try dupeStrings(a, url.headers),
            .had_headers = url.had_headers,
        } },
    };
    job.temp = try a.dupe(u8, src.temp);
    job.needs = try dupeOptional(a, src.needs);
    job.device = try dupeOptional(a, src.device);
    job.settings = try dupeOptional(a, src.settings);
    job.reads = try dupeOptional(a, src.reads);
    job.writes = try dupeOptional(a, src.writes);
    job.finish = try dupeOptional(a, src.finish);
    job.cut_ext = try dupeOptional(a, src.cut_ext);
    job.running_on = try dupeOptional(a, src.running_on);
    job.error_text = try dupeOptional(a, src.error_text);
    job.guest_of = try dupeOptional(a, src.guest_of);
    job.via = try dupeStrings(a, src.via);
    if (src.cut) |cut| job.cut = .{ .path = try a.dupe(u8, cut.path), .ready = cut.ready };
    job.memory = arena.state;
    return job;
}

/// Whether it is a host's, not one of this machine's clients.
pub fn isGuest(job: *const Job) bool {
    return job.guest_of != null;
}

/// Whether a device has it, cutting to downloading.
pub fn isUnderway(job: *const Job) bool {
    return switch (job.state) {
        .cutting, .uploading, .rendering, .paused, .downloading => true,
        .waiting, .done, .failed => false,
    };
}

/// Whether the daemon still has to move it to its output.
pub fn needsFinishing(job: *const Job) bool {
    return job.state == .done and job.finish != null and job.finished == null;
}

/// Whether its output is rendered but can't be moved, so the temp output is all there is.
pub fn isStuck(job: *const Job) bool {
    return job.state == .failed and std.mem.eql(u8, job.error_text orelse "", constants.move_error);
}

/// Forgets what an older run left, for one that runs again.
pub fn forgetRun(job: *Job) void {
    job.running_on = null;
    job.pid = null;
    job.out_of_reach_ms = null;
    job.finished = null;
    job.started_ms = null;
    job.ended_ms = null;
    job.is_counted = false;
}

/// Whether it is, or was when it got `done`, on the device `name`.
pub fn isOn(job: *const Job, name: []const u8) bool {
    return if (job.running_on) |on| std.mem.eql(u8, on, name) else false;
}

/// Whether one of the two writes a file the other one reads or writes, so they can't go in any order.
pub fn sharesFile(job: *const Job, other: *const Job) bool {
    return samePath(job.writes, other.reads) or samePath(job.reads, other.writes) or samePath(job.writes, other.writes);
}

fn samePath(a: ?[]const u8, b: ?[]const u8) bool {
    return a != null and b != null and std.mem.eql(u8, a.?, b.?);
}

/// Whether it was queued with URL headers that a restart lost.
pub fn lostHeaders(job: *const Job) bool {
    return job.input == .url and job.input.url.had_headers and job.input.url.headers.len == 0;
}

/// The file another device gets: the cut once it is there, else the whole input. Null for a URL.
pub fn fileToSend(job: *const Job) ?[]const u8 {
    if (job.cut) |cut| if (cut.ready) return cut.path;
    return switch (job.input) {
        .path => |path| path,
        .url => null,
    };
}

/// Whether a cut has to be made before another device gets it.
pub fn needsCut(job: *const Job) bool {
    return job.cut_ext != null and job.settings != null and job.input == .path and !(job.cut != null and job.cut.?.ready);
}

/// A cut is written to a copy of `path`, on a job made by `clone`.
pub fn startCut(job: *Job, gpa: Allocator, path: []const u8) Allocator.Error!void {
    var arena = job.memory.promote(gpa);
    defer job.memory = arena.state;
    job.cut = .{ .path = try arena.allocator().dupe(u8, path), .ready = false };
}

/// There can't be a cut, so the whole input is sent.
pub fn refuseCut(job: *Job) void {
    job.cut_ext = null;
    job.cut = null;
}

/// Sets `running_on` to a copy of `name`, on a job made by `clone`.
pub fn setRunningOn(job: *Job, gpa: Allocator, name: []const u8) Allocator.Error!void {
    var arena = job.memory.promote(gpa);
    defer job.memory = arena.state;
    job.running_on = try arena.allocator().dupe(u8, name);
}

/// The machine `name` is called `to` now. True when the job was on it, pinned to it or came from it. For a job made by `clone`.
pub fn renameDevice(job: *Job, gpa: Allocator, name: []const u8, to: []const u8) Allocator.Error!bool {
    const is_pinned = if (job.device) |device| std.mem.eql(u8, device, name) else false;
    const is_from = if (job.guest_of) |host| std.mem.eql(u8, host, name) else false;
    if (!is_pinned and !is_from and !job.isOn(name)) return false;
    var arena = job.memory.promote(gpa);
    defer job.memory = arena.state;
    const copy = try arena.allocator().dupe(u8, to);
    if (job.isOn(name)) job.running_on = copy;
    if (is_pinned) job.device = copy;
    if (is_from) job.guest_of = copy;
    return true;
}

/// Whether `out_of_reach_ms` goes on for at least `grace_s`, starts it when it isn't running.
pub fn isOutOfReachFor(job: *Job, grace_s: u32, now_ms: i64) bool {
    const since = job.out_of_reach_ms orelse since: {
        job.out_of_reach_ms = now_ms;
        break :since now_ms;
    };
    return now_ms - since >= @as(i64, grace_s) * std.time.ms_per_s;
}

/// Frees a job made by `clone`.
pub fn deinit(job: *Job, gpa: Allocator) void {
    job.memory.promote(gpa).deinit();
    job.* = undefined;
}

/// Sets `error_text` to a copy of `text`, on a job made by `clone`.
pub fn setError(job: *Job, gpa: Allocator, text: []const u8) Allocator.Error!void {
    var arena = job.memory.promote(gpa);
    defer job.memory = arena.state;
    job.error_text = try arena.allocator().dupe(u8, text);
}

/// Sets `temp` to a copy of `path`, on a job made by `clone`.
pub fn setTemp(job: *Job, gpa: Allocator, path: []const u8) Allocator.Error!void {
    var arena = job.memory.promote(gpa);
    defer job.memory = arena.state;
    job.temp = try arena.allocator().dupe(u8, path);
}

/// Sets `settings` to a copy of `text`, and `writes` and `finish` to ones of `path` and `finish` if there are any,
/// on a job made by `clone`.
pub fn setSettings(job: *Job, gpa: Allocator, text: []const u8, path: ?[]const u8, finish: ?[]const u8) Allocator.Error!void {
    var arena = job.memory.promote(gpa);
    defer job.memory = arena.state;
    job.settings = try arena.allocator().dupe(u8, text);
    if (path) |new| job.writes = try arena.allocator().dupe(u8, new);
    if (finish) |new| job.finish = try arena.allocator().dupe(u8, new);
}

/// Writes the job as an object in `queue.json`, without its headers.
pub fn write(job: *const Job, jw: *Stringify) Stringify.Error!void {
    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(job.id);
    try jw.objectField("owner");
    try jw.write(job.owner);
    try jw.objectField("args");
    try jw.write(job.args);
    try jw.objectField("input");
    try writeInput(job.input, jw);
    try jw.objectField("temp");
    try jw.write(job.temp);
    if (job.needs) |needs| try writeRawField(jw, "needs", needs);
    if (job.device) |device| {
        try jw.objectField("device");
        try jw.write(device);
    }
    if (job.settings) |settings| try writeRawField(jw, "settings", settings);
    if (job.reads) |path| {
        try jw.objectField("reads");
        try jw.write(path);
    }
    if (job.writes) |path| {
        try jw.objectField("writes");
        try jw.write(path);
    }
    if (job.cut_ext) |ext| {
        try jw.objectField("cut_ext");
        try jw.write(ext);
    }
    if (job.finish) |finish| try writeRawField(jw, "finish", finish);
    if (job.finished) |finished| {
        try jw.objectField("finished");
        try jw.write(finished);
    }
    if (job.cut) |cut| {
        try jw.objectField("cut");
        try jw.write(cut);
    }
    try jw.objectField("state");
    try jw.write(@tagName(job.state));
    try jw.objectField("held");
    try jw.write(job.held_by != null);
    try jw.objectField("held_by");
    try jw.write(job.held_by);
    try jw.objectField("claimed");
    try jw.write(job.claimed);
    try jw.objectField("running_on");
    try jw.write(job.running_on);
    try jw.objectField("pid");
    try jw.write(job.pid);
    try jw.objectField("error");
    try jw.write(job.error_text);
    try jw.endObject();
}

fn writeInput(input: Input, jw: *Stringify) Stringify.Error!void {
    try jw.beginObject();
    switch (input) {
        .path => |path| {
            try jw.objectField("path");
            try jw.write(path);
        },
        .url => |url| {
            try jw.objectField("url");
            try jw.write(url.url);
            try jw.objectField("had_headers");
            try jw.write(url.had_headers);
        },
    }
    try jw.endObject();
}

fn writeRawField(jw: *Stringify, key: []const u8, raw: []const u8) Stringify.Error!void {
    try jw.objectField(key);
    try jw.beginWriteRaw();
    try jw.writer.writeAll(raw);
    jw.endWriteRaw();
}

fn readRaw(arena: Allocator, obj: ObjectMap, key: []const u8) fields.Error!?[]const u8 {
    const value = fields.optional(obj, key) orelse return null;
    return try Stringify.valueAlloc(arena, value, .{});
}

fn readArgs(arena: Allocator, obj: ObjectMap, diag: *fields.Diagnostic) fields.Error![]const []const u8 {
    const items = try fields.array(obj, "args", diag);
    return readStrings(arena, items, "args", diag);
}

fn readStrings(arena: Allocator, items: []const Value, key: []const u8, diag: *fields.Diagnostic) fields.Error![]const []const u8 {
    const out = try arena.alloc([]const u8, items.len);
    for (items, out) |item, *slot| {
        if (item != .string) return fields.fail(diag, key, error.WrongType);
        slot.* = item.string;
    }
    return out;
}

fn readInput(arena: Allocator, obj: ObjectMap, diag: *fields.Diagnostic) fields.Error!Input {
    const input = try fields.object(obj, "input", diag);
    if (try fields.optionalString(input, "path", diag)) |path| return .{ .path = path };
    const url = try fields.string(input, "url", diag);
    const headers = try readHeaders(arena, input, diag);
    return .{ .url = .{ .url = url, .headers = headers, .had_headers = headers.len > 0 } };
}

fn readHeaders(arena: Allocator, input: ObjectMap, diag: *fields.Diagnostic) fields.Error![]const []const u8 {
    const value = fields.optional(input, "headers") orelse return &.{};
    if (value != .array) return fields.fail(diag, "headers", error.WrongType);
    return readStrings(arena, value.array.items, "headers", diag);
}

fn dupeStrings(a: Allocator, items: []const []const u8) Allocator.Error![]const []const u8 {
    const out = try a.alloc([]const u8, items.len);
    for (items, out) |item, *slot| slot.* = try a.dupe(u8, item);
    return out;
}

fn dupeOptional(a: Allocator, text: ?[]const u8) Allocator.Error!?[]const u8 {
    return if (text) |t| try a.dupe(u8, t) else null;
}

fn expectWritten(job: *const Job, expected: []const u8) !void {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    var jw: Stringify = .{ .writer = &aw.writer };
    try job.write(&jw);
    try std.testing.expectEqualStrings(expected, aw.written());
}

test "a job with a path input writes the documented fields" {
    var job = try test_util.job(std.testing.allocator,
        \\{"id":"a","owner":7,"args":["ffmpeg","-i","{input}","{output}"],"input":{"path":"/v/a.mkv"},"temp":"/t/a.tmp","device":"phone"}
    );
    defer job.deinit(std.testing.allocator);
    try expectWritten(&job,
        \\{"id":"a","owner":7,"args":["ffmpeg","-i","{input}","{output}"],"input":{"path":"/v/a.mkv"},"temp":"/t/a.tmp","device":"phone","state":"waiting","held":false,"held_by":null,"claimed":null,"running_on":null,"pid":null,"error":null}
    );
}

test "the files a job reads and writes are saved and read back" {
    const gpa = std.testing.allocator;
    var job = try test_util.job(gpa,
        \\{"id":"a","owner":7,"args":[],"input":{"path":"/v/a.mkv"},"temp":"t","reads":"/v/a.mkv","writes":"/v/b.mkv"}
    );
    defer job.deinit(gpa);
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var jw: Stringify = .{ .writer = &aw.writer };
    try job.write(&jw);
    var again = try test_util.job(gpa, aw.written());
    defer again.deinit(gpa);
    try std.testing.expectEqualStrings("/v/a.mkv", again.reads.?);
    try std.testing.expectEqualStrings("/v/b.mkv", again.writes.?);
}

test "what is left to finish is saved as it came, one that can't be read is refused" {
    const gpa = std.testing.allocator;
    const finish = "{\"output\":\"/o/b.mkv\",\"sources\":[{\"path\":\"/v/a.mkv\",\"size\":5,\"duration\":2.50}]}";
    var job = try test_util.job(gpa, "{\"id\":\"a\",\"owner\":7,\"args\":[],\"input\":{\"path\":\"p\"},\"temp\":\"t\",\"finish\":" ++ finish ++ "}");
    defer job.deinit(gpa);
    try std.testing.expect(!job.needsFinishing());
    job.state = .done;
    try std.testing.expect(job.needsFinishing());
    job.finished = .{ .output_size = 12, .render_s = 1.5 };
    try std.testing.expect(!job.needsFinishing());
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var jw: Stringify = .{ .writer = &aw.writer };
    try job.write(&jw);
    var parsed = try std.json.parseFromSlice(Value, gpa, aw.written(), fields.parse_options);
    defer parsed.deinit();
    var diag: fields.Diagnostic = .{};
    const again = try fromSaved(parsed.arena.allocator(), parsed.value.object, &diag);
    try std.testing.expectEqualStrings(finish, again.finish.?);
    try std.testing.expectEqual(job.finished, again.finished);
    try std.testing.expectError(error.WrongType, test_util.job(gpa, "{\"id\":\"a\",\"owner\":7,\"args\":[],\"input\":{\"path\":\"p\"},\"temp\":\"t\",\"finish\":{\"output\":\"b.mkv\",\"sources\":[]}}"));
}

test "settings and needs keep their text, numbers included" {
    const settings =
        \\{"a":{"b":[1,2.50,-3e2,{"c":null}],"d":"x\"y"},"e":true,"f":12345678901234567890}
    ;
    var job = try test_util.job(std.testing.allocator,
        \\{"id":"a","owner":1,"args":[],"input":{"path":"p"},"temp":"t","needs":{"encoder":"libsvtav1","features":["setts"]},"settings":
    ++ settings ++ "}");
    defer job.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(settings, job.settings.?);
    try std.testing.expectEqualStrings("{\"encoder\":\"libsvtav1\",\"features\":[\"setts\"]}", job.needs.?);
}

test "url headers are kept in memory and never written" {
    var job = try test_util.job(std.testing.allocator,
        \\{"id":"a","owner":1,"args":[],"input":{"url":"https://x/v","headers":["Cookie: secret"]},"temp":"t"}
    );
    defer job.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), job.input.url.headers.len);
    try std.testing.expect(job.input.url.had_headers);
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    var jw: Stringify = .{ .writer = &aw.writer };
    try job.write(&jw);
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "secret") == null);
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "\"had_headers\":true") != null);
}

test "a job without headers was not queued with any" {
    var job = try test_util.job(std.testing.allocator,
        \\{"id":"a","owner":1,"args":[],"input":{"url":"https://x/v"},"temp":"t"}
    );
    defer job.deinit(std.testing.allocator);
    try std.testing.expect(!job.input.url.had_headers);
}

test "fromSaved reads the daemon's own fields back" {
    const gpa = std.testing.allocator;
    const text =
        \\{"id":"a","owner":1,"args":["f"],"input":{"url":"https://x/v","had_headers":true},"temp":"t","state":"done","held":true,"held_by":8,"claimed":9,"running_on":"local","pid":321,"error":"x"}
    ;
    var parsed = try std.json.parseFromSlice(Value, gpa, text, fields.parse_options);
    defer parsed.deinit();
    var diag: fields.Diagnostic = .{};
    const job = try fromSaved(parsed.arena.allocator(), parsed.value.object, &diag);
    try std.testing.expectEqual(State.done, job.state);
    try std.testing.expectEqual(@as(?u32, 8), job.held_by);
    try std.testing.expectEqual(@as(?u32, 9), job.claimed);
    try std.testing.expectEqualStrings("local", job.running_on.?);
    try std.testing.expectEqual(@as(?u32, 321), job.pid);
    try std.testing.expectEqualStrings("x", job.error_text.?);
    try std.testing.expect(job.input.url.had_headers);
    try std.testing.expectEqual(@as(usize, 0), job.input.url.headers.len);
}

test "a job missing a field or with a wrong type names the field" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { text: []const u8, field: []const u8, err: anyerror }{
        .{ .text = "{\"owner\":1,\"args\":[],\"input\":{\"path\":\"p\"},\"temp\":\"t\"}", .field = "id", .err = error.MissingField },
        .{ .text = "{\"id\":\"a\",\"owner\":\"1\",\"args\":[],\"input\":{\"path\":\"p\"},\"temp\":\"t\"}", .field = "owner", .err = error.WrongType },
        .{ .text = "{\"id\":\"a\",\"owner\":1,\"args\":[1],\"input\":{\"path\":\"p\"},\"temp\":\"t\"}", .field = "args", .err = error.WrongType },
        .{ .text = "{\"id\":\"a\",\"owner\":1,\"args\":[],\"input\":{},\"temp\":\"t\"}", .field = "url", .err = error.MissingField },
        .{ .text = "{\"id\":\"a\",\"owner\":1,\"args\":[],\"input\":{\"url\":\"u\",\"headers\":\"x\"},\"temp\":\"t\"}", .field = "headers", .err = error.WrongType },
        .{ .text = "{\"id\":\"a\",\"owner\":-1,\"args\":[],\"input\":{\"path\":\"p\"},\"temp\":\"t\"}", .field = "owner", .err = error.WrongType },
    };
    for (cases) |case| {
        var parsed = try std.json.parseFromSlice(Value, gpa, case.text, fields.parse_options);
        defer parsed.deinit();
        var diag: fields.Diagnostic = .{};
        try std.testing.expectError(case.err, fromObject(parsed.arena.allocator(), parsed.value.object, &diag));
        try std.testing.expectEqualStrings(case.field, diag.field);
    }
}

test "setError copies the text into the job" {
    var job = try test_util.job(std.testing.allocator,
        \\{"id":"a","owner":1,"args":[],"input":{"path":"p"},"temp":"t"}
    );
    defer job.deinit(std.testing.allocator);
    var text = "headers".*;
    try job.setError(std.testing.allocator, &text);
    text[0] = 'X';
    try std.testing.expectEqualStrings("headers", job.error_text.?);
}
