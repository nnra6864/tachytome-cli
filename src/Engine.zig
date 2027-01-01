//! Answers the requests that need Tachytome's Lua, see `Script`: makes jobs out of files, marks and options, joins
//! files, says which options there are.
//! A request is kept in `making/` until its job is in the saved queue, so a crash loses none. The answer goes to
//! `answers/<id>.json`.
//!
//! Each runs on its own thread, which keeps pointers into its `Making`.

const std = @import("std");
const atomic_file = @import("atomic_file.zig");
const constants = @import("constants.zig");
const fields = @import("fields.zig");
const file_key = @import("file_key.zig");
const Hub = @import("Hub.zig");
const Job = @import("Job.zig");
const log = @import("log.zig");
const Queue = @import("Queue.zig");
const request = @import("request.zig");
const Script = @import("Script.zig");

const Engine = @This();
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Value = std.json.Value;

const lost_headers_reply = "{\"ok\":false,\"code\":\"headers\",\"text\":\"a restart lost the headers of the URL\"}";
const name_max = constants.job_id_max_bytes + constants.request_ext.len;

/// The folders it works with.
pub const Dirs = struct {
    making: Io.Dir,
    answers: Io.Dir,
};

/// One request.
const Making = struct {
    arena: std.heap.ArenaAllocator.State,
    id: []const u8,
    at: ?usize,
    /// The request as JSON.
    text: []const u8,
    /// What `making/` gets, see `request.Task`.
    saved: []const u8,
    /// The file it's made from, spelled like `reads` of a job.
    reads: ?[]const u8,
    run: Script.Run = .{},
    is_quick: bool,
    is_saved: bool,
    is_cancelled: bool = false,
    /// What `answers/<id>.json` gets once the queue is saved, null for a cancelled one.
    reply: ?[]const u8 = null,
    is_over: bool = false,
    /// When its answer last got the progress of its download.
    told_ms: ?i64 = null,

    fn destroy(m: *Making, gpa: Allocator) void {
        m.run.deinit(gpa);
        m.arena.promote(gpa).deinit();
        gpa.destroy(m);
    }
};

gpa: Allocator,
makings: std.ArrayList(*Making) = .empty,

/// Nothing to make yet.
pub fn init(gpa: Allocator) Engine {
    return .{ .gpa = gpa };
}

/// Stops what runs and frees everything. The requests stay in `making/` for the next daemon.
pub fn deinit(engine: *Engine) void {
    for (engine.makings.items) |m| m.run.requestStop();
    for (engine.makings.items) |m| m.destroy(engine.gpa);
    engine.makings.deinit(engine.gpa);
    engine.* = undefined;
}

/// Takes a request, `settle` saves it. One with an id that is being made already changes nothing.
pub fn add(engine: *Engine, task: request.Task) Allocator.Error!void {
    if (engine.find(task.id) != null) return log.warn("{s} is already being made", .{task.id});
    const gpa = engine.gpa;
    try engine.makings.ensureUnusedCapacity(gpa, 1);
    const m = try gpa.create(Making);
    errdefer gpa.destroy(m);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    m.* = .{
        .arena = undefined,
        .id = try a.dupe(u8, task.id),
        .at = task.at,
        .text = try a.dupe(u8, task.text),
        .saved = try a.dupe(u8, task.saved),
        .reads = if (task.file) |file| try file_key.of(a, file) else null,
        .is_quick = task.is_quick,
        .is_saved = task.is_quick,
        .is_over = task.lost_headers,
        .reply = if (task.lost_headers) lost_headers_reply else null,
    };
    m.arena = arena.state;
    engine.makings.appendAssumeCapacity(m);
}

/// Ends the one with `id`, it gets no answer. False when there is none.
pub fn cancel(engine: *Engine, id: []const u8) bool {
    const m = engine.find(id) orelse return false;
    m.is_cancelled = true;
    m.run.requestStop();
    return true;
}

/// Whether something is being made.
pub fn isBusy(engine: *const Engine) bool {
    return engine.makings.items.len > 0;
}

/// Whether something is made from the file with `key`.
pub fn reads(engine: *const Engine, key: []const u8) bool {
    for (engine.makings.items) |m| if (m.reads) |file| if (std.mem.eql(u8, file, key)) return true;
    return false;
}

fn find(engine: *const Engine, id: []const u8) ?*Making {
    for (engine.makings.items) |m| if (std.mem.eql(u8, m.id, id)) return m;
    return null;
}

/// Takes the requests the last daemon left, except those whose job made it into the queue. Call it once the queue is loaded.
pub fn load(engine: *Engine, io: Io, dirs: Dirs, queue: *const Queue) void {
    var it = dirs.making.iterate();
    while (it.next(io) catch |e| return log.warn("cannot list {s}: {t}", .{ constants.making_dir_name, e })) |entry| {
        const id = std.mem.cutSuffix(u8, entry.name, constants.request_ext) orelse continue;
        if (queue.find(id) != null) {
            deleteRequest(io, dirs.making, id);
            continue;
        }
        engine.loadOne(io, dirs.making, entry.name) catch |e| {
            log.warn("cannot use {s}: {t}", .{ entry.name, e });
            deleteRequest(io, dirs.making, id);
        };
    }
}

fn loadOne(engine: *Engine, io: Io, dir: Io.Dir, name: []const u8) !void {
    const text = try dir.readFileAlloc(io, name, engine.gpa, .limited(constants.request_max_bytes));
    defer engine.gpa.free(text);
    var diag: fields.Diagnostic = .{};
    var req = try request.parse(engine.gpa, text, &diag);
    defer req.deinit();
    const task = switch (req.body) {
        .make, .join => |task| task,
        else => return error.NoTask,
    };
    try engine.add(task);
    engine.find(task.id).?.is_saved = true;
}

/// Saves new requests to `making/`. Call it before their files in `in/` are deleted.
pub fn save(engine: *Engine, io: Io, dirs: Dirs) void {
    for (engine.makings.items) |m| {
        if (m.is_saved) continue;
        m.is_saved = true;
        var buf: [name_max]u8 = undefined;
        atomic_file.write(io, dirs.making, fileName(&buf, m.id), m.saved) catch |e| log.warn("could not save the request {s}: {t}", .{ m.id, e });
    }
}

/// Starts what waits and queues the jobs of what is done. Call every tick, then save the queue, then `settle`.
pub fn poll(engine: *Engine, io: Io, hub: *Hub) void {
    var running: [2]usize = .{ 0, 0 };
    for (engine.makings.items) |m| {
        if (m.is_over) continue;
        if (m.run.isDone()) engine.finish(hub, m);
        if (m.run.thread == null and m.is_cancelled) m.is_over = true;
        if (m.run.thread != null and !m.is_over) running[@intFromBool(m.is_quick)] += 1;
    }
    for (engine.makings.items) |m| {
        const lane = &running[@intFromBool(m.is_quick)];
        if (m.run.thread != null or m.is_over or lane.* >= constants.makings_max) continue;
        m.run.start(engine.gpa, io, m.text) catch |e| return log.err("cannot start making {s}: {t}", .{ m.id, e });
        lane.* += 1;
    }
}

fn finish(engine: *Engine, hub: *Hub, m: *Making) void {
    m.is_over = true;
    if (m.is_cancelled) return;
    var arena = m.arena.promote(engine.gpa);
    defer m.arena = arena.state;
    const a = arena.allocator();
    m.reply = reply: {
        const text = m.run.answer catch |e| break :reply failure(a, e);
        break :reply engine.queueAnswer(a, hub, m, text) catch |e| failure(a, e);
    };
}

fn failure(arena: Allocator, e: anyerror) ?[]const u8 {
    log.err("cannot make a render: {t}", .{e});
    return std.fmt.allocPrint(arena, "{{\"ok\":false,\"code\":\"error\",\"text\":\"{t}\"}}", .{e}) catch null;
}

/// Queues the job in the answer, and returns the answer without it.
fn queueAnswer(engine: *Engine, arena: Allocator, hub: *Hub, m: *const Making, text: []const u8) ![]const u8 {
    const value = try std.json.parseFromSliceLeaky(Value, arena, text, fields.parse_options);
    if (value != .object) return error.InvalidAnswer;
    var answer = value.object;
    const taken = answer.get("taken");
    _ = answer.orderedRemove("taken");
    const job_value = answer.get("job") orelse return std.json.Stringify.valueAlloc(arena, Value{ .object = answer }, .{});
    _ = answer.orderedRemove("job");
    if (job_value != .object) return error.InvalidAnswer;
    var diag: fields.Diagnostic = .{};
    const job = Job.fromObject(arena, job_value.object, &diag) catch |e| {
        log.err("make: {s} of the job: {t}", .{ diag.field, e });
        return e;
    };
    // Lua looked before others that were made meanwhile got queued.
    if (taken) |refusal| if (refusal == .object and hub.queue.willWrite(job.writes)) {
        var it = refusal.object.iterator();
        while (it.next()) |entry| try answer.put(arena, entry.key_ptr.*, entry.value_ptr.*);
        return std.json.Stringify.valueAlloc(arena, Value{ .object = answer }, .{});
    };
    if (try hub.queue.submit(engine.gpa, &job, m.at)) hub.queue_dirty = true;
    return std.json.Stringify.valueAlloc(arena, Value{ .object = answer }, .{});
}

/// Writes how far downloads are to their answers, which have no `ok` yet.
pub fn tell(engine: *Engine, io: Io, dirs: Dirs, now_ms: i64) void {
    for (engine.makings.items) |m| {
        if (m.is_over or m.is_cancelled) continue;
        const download = m.run.currentDownload() orelse continue;
        if (m.told_ms) |last| if (now_ms - last < constants.download_tell_ms) continue;
        m.told_ms = now_ms;
        tellOne(engine.gpa, io, dirs.answers, m.id, download) catch |e| log.warn("cannot tell how far {s} is: {t}", .{ m.id, e });
    }
}

fn tellOne(gpa: Allocator, io: Io, dir: Io.Dir, id: []const u8, download: Script.Download) !void {
    var buf: [constants.progress_block_max_bytes]u8 = undefined;
    const text = try std.json.Stringify.valueAlloc(gpa, .{
        .state = "downloading",
        .progress = readProgress(io, download.progress_path, &buf) catch |e| switch (e) {
            error.FileNotFound => "",
            else => return e,
        },
        .duration = download.duration,
    }, .{});
    defer gpa.free(text);
    var name_buf: [name_max]u8 = undefined;
    try atomic_file.write(io, dir, fileName(&name_buf, id), text);
}

/// The last whole block ffmpeg wrote.
fn readProgress(io: Io, path: []const u8, buf: []u8) ![]const u8 {
    const file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const size = (try file.stat(io)).size;
    const text = buf[0..try file.readPositionalAll(io, buf, size -| buf.len)];
    const last = std.mem.findLast(u8, text, "progress=") orelse return "";
    const end = std.mem.findScalarPos(u8, text, last, '\n') orelse text.len;
    const before = std.mem.findLast(u8, text[0..last], "progress=") orelse return text[0..end];
    const start = std.mem.findScalarPos(u8, text, before, '\n') orelse before;
    return std.mem.trimStart(u8, text[start..end], "\n");
}

/// Writes the answers and forgets their requests. Call it once the queue is saved.
pub fn settle(engine: *Engine, io: Io, dirs: Dirs) void {
    var i = engine.makings.items.len;
    while (i > 0) {
        i -= 1;
        const m = engine.makings.items[i];
        if (!m.is_over) continue;
        var buf: [name_max]u8 = undefined;
        if (m.reply) |reply| atomic_file.write(io, dirs.answers, fileName(&buf, m.id), reply) catch |e| {
            log.warn("could not write the answer to {s}: {t}", .{ m.id, e });
        } else if (m.told_ms != null) deleteFile(io, dirs.answers, fileName(&buf, m.id));
        deleteRequest(io, dirs.making, m.id);
        _ = engine.makings.orderedRemove(i);
        m.destroy(engine.gpa);
    }
}

/// Deletes the answers whoever asked has read by now.
pub fn sweepAnswers(io: Io, dir: Io.Dir) void {
    const now_s = Io.Clock.real.now(io).toSeconds();
    var it = dir.iterate();
    while (it.next(io) catch |e| return log.warn("cannot list {s}: {t}", .{ constants.answers_dir_name, e })) |entry| {
        if (entry.kind != .file) continue;
        const info = dir.statFile(io, entry.name, .{}) catch continue;
        if (now_s - info.mtime.toSeconds() < constants.answer_keep_s) continue;
        dir.deleteFile(io, entry.name) catch |e| log.warn("cannot delete the answer {s}: {t}", .{ entry.name, e });
    }
}

fn deleteFile(io: Io, dir: Io.Dir, name: []const u8) void {
    dir.deleteFile(io, name) catch |e| {
        if (e != error.FileNotFound) log.warn("cannot delete {s}: {t}", .{ name, e });
    };
}

fn fileName(buf: *[name_max]u8, id: []const u8) []const u8 {
    // `request.parse` only lets ids through that fit.
    return std.fmt.bufPrint(buf, "{s}{s}", .{ id, constants.request_ext }) catch unreachable;
}

fn deleteRequest(io: Io, dir: Io.Dir, id: []const u8) void {
    var buf: [name_max]u8 = undefined;
    if (id.len > constants.job_id_max_bytes) return;
    deleteFile(io, dir, fileName(&buf, id));
}

const Rig = struct {
    hub: Hub,
    engine: Engine,
    making: std.testing.TmpDir,
    answers: std.testing.TmpDir,

    fn init() Rig {
        const gpa = std.testing.allocator;
        return .{
            .hub = Hub.init(gpa, false),
            .engine = .init(gpa),
            .making = std.testing.tmpDir(.{ .iterate = true }),
            .answers = std.testing.tmpDir(.{ .iterate = true }),
        };
    }

    fn deinit(rig: *Rig) void {
        rig.engine.deinit();
        rig.hub.deinit();
        rig.making.cleanup();
        rig.answers.cleanup();
    }

    fn dirs(rig: *Rig) Dirs {
        return .{ .making = rig.making.dir, .answers = rig.answers.dir };
    }

    fn make(rig: *Rig, id: []const u8) !void {
        var buf: [256]u8 = undefined;
        const text = try std.fmt.bufPrint(&buf, "{{\"type\":\"make\",\"version\":1,\"client\":7,\"id\":\"{s}\",\"file\":\"/v/a.mkv\",\"config\":\"/nonexistent\",\"options\":{{\"nope\":1}}}}", .{id});
        rig.hub.engine = &rig.engine;
        defer rig.hub.engine = null;
        try rig.hub.handleText(text);
        rig.engine.save(std.testing.io, rig.dirs());
    }

    fn has(dir: Io.Dir, name: []const u8) bool {
        dir.access(std.testing.io, name, .{}) catch return false;
        return true;
    }

    fn answer(rig: *Rig, m: *const Making, text: []const u8) !std.json.Parsed(Value) {
        const gpa = std.testing.allocator;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        return std.json.parseFromSlice(Value, gpa, try rig.engine.queueAnswer(arena.allocator(), &rig.hub, m, text), .{ .allocate = .alloc_always });
    }
};

test "a request is saved, answered and forgotten" {
    const io = std.testing.io;
    var rig: Rig = .init();
    defer rig.deinit();
    try rig.make("a");
    try rig.make("a");
    try std.testing.expectEqual(1, rig.engine.makings.items.len);
    try std.testing.expect(Rig.has(rig.making.dir, "a.json") and rig.engine.reads("/v/a.mkv"));
    while (rig.engine.isBusy()) {
        rig.engine.poll(io, &rig.hub);
        rig.engine.settle(io, rig.dirs());
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    try std.testing.expect(!Rig.has(rig.making.dir, "a.json"));
    var buf: [256]u8 = undefined;
    const text = try rig.answers.dir.readFile(io, "a.json", &buf);
    try std.testing.expect(std.mem.find(u8, text, "\"code\":\"option\"") != null);
}

test "a cancelled one ends without an answer" {
    const io = std.testing.io;
    var rig: Rig = .init();
    defer rig.deinit();
    try rig.make("a");
    try std.testing.expect(rig.engine.cancel("a"));
    try std.testing.expect(!rig.engine.cancel("b"));
    rig.engine.poll(io, &rig.hub);
    rig.engine.settle(io, rig.dirs());
    try std.testing.expect(!rig.engine.isBusy());
    try std.testing.expect(!Rig.has(rig.making.dir, "a.json") and !Rig.has(rig.answers.dir, "a.json"));
}

test "the next daemon goes on with what was left, unless the job is in the queue already" {
    const io = std.testing.io;
    var rig: Rig = .init();
    defer rig.deinit();
    try rig.make("a");
    try rig.make("b");
    try rig.making.dir.writeFile(io, .{ .sub_path = "c.json", .data = "{" });
    try rig.hub.handleText("{\"type\":\"submit\",\"version\":1,\"client\":7," ++ job_b[1..]);
    var next: Engine = .init(std.testing.allocator);
    defer next.deinit();
    next.load(io, rig.dirs(), &rig.hub.queue);
    try std.testing.expectEqual(1, next.makings.items.len);
    try std.testing.expectEqualStrings("a", next.makings.items[0].id);
    try std.testing.expect(!Rig.has(rig.making.dir, "b.json") and !Rig.has(rig.making.dir, "c.json"));
}

test "headers of a request are never saved, so a restart gives it back as failed" {
    const io = std.testing.io;
    var rig: Rig = .init();
    defer rig.deinit();
    rig.hub.engine = &rig.engine;
    try rig.hub.handleText("{\"type\":\"make\",\"version\":1,\"client\":7,\"id\":\"a\",\"file\":\"https://x/v\",\"headers\":[\"Cookie: secret\"]}");
    try std.testing.expect(std.mem.find(u8, rig.engine.makings.items[0].text, "secret") != null);
    rig.engine.save(io, rig.dirs());
    var buf: [512]u8 = undefined;
    try std.testing.expect(std.mem.find(u8, try rig.making.dir.readFile(io, "a.json", &buf), "secret") == null);

    var next: Engine = .init(std.testing.allocator);
    defer next.deinit();
    next.load(io, rig.dirs(), &rig.hub.queue);
    next.poll(io, &rig.hub);
    next.settle(io, rig.dirs());
    try std.testing.expect(!next.isBusy());
    try std.testing.expect(std.mem.find(u8, try rig.answers.dir.readFile(io, "a.json", &buf), "\"headers\"") != null);
}

test "how far a download is, is its last whole block" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "p", .data = "out_time_us=1\nprogress=continue\nout_time_us=2\nprogress=continue\nout_ti" });
    const path = try tmp.dir.realPathFileAlloc(io, "p", std.testing.allocator);
    defer std.testing.allocator.free(path);
    try tellOne(std.testing.allocator, io, tmp.dir, "a", .{ .progress_path = path, .duration = 9 });
    var buf: [256]u8 = undefined;
    const text = try tmp.dir.readFile(io, "a.json", &buf);
    try std.testing.expect(std.mem.find(u8, text, "\"out_time_us=2\\nprogress=continue\"") != null);
}

const job_a = "{\"id\":\"a\",\"owner\":7,\"args\":[\"ffmpeg\"],\"input\":{\"path\":\"/v/a\"},\"temp\":\"/t/a\",\"writes\":\"/o/a\"}";
const job_b = "{\"id\":\"b\",\"owner\":7,\"args\":[\"ffmpeg\"],\"input\":{\"path\":\"/v/a\"},\"temp\":\"/t/b\",\"writes\":\"/o/a\"}";

test "the job of an answer is queued, one whose output another got first is refused" {
    var rig: Rig = .init();
    defer rig.deinit();
    try rig.make("a");
    const m = rig.engine.makings.items[0];
    const taken = ",\"taken\":{\"ok\":false,\"code\":\"exists\",\"text\":\"there\"}}";
    var first = try rig.answer(m, "{\"ok\":true,\"name\":\"a\",\"job\":" ++ job_a ++ taken);
    defer first.deinit();
    try std.testing.expect(first.value.object.get("ok").?.bool and first.value.object.get("job") == null);
    try std.testing.expect(rig.hub.queue.find("a") != null and rig.hub.queue_dirty);

    var second = try rig.answer(m, "{\"ok\":true,\"name\":\"b\",\"job\":" ++ job_b ++ taken);
    defer second.deinit();
    try std.testing.expect(!second.value.object.get("ok").?.bool);
    try std.testing.expectEqualStrings("exists", second.value.object.get("code").?.string);
    try std.testing.expect(rig.hub.queue.find("b") == null);

    var forced = try rig.answer(m, "{\"ok\":true,\"job\":" ++ job_b ++ "}");
    defer forced.deinit();
    try std.testing.expect(rig.hub.queue.find("b") != null);
}
