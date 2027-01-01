//! Finishes renders: moves the output into place, counts it and trashes sources nothing needs any more.
//! One thing at a time and on its own thread, so the main loop never waits for a slow drive or a trash program.
//!
//! The thread keeps a pointer to the finisher, so it must not move once something started.

const std = @import("std");
const constants = @import("constants.zig");
const fields = @import("fields.zig");
const file_key = @import("file_key.zig");
const Finish = @import("Finish.zig");
const Hub = @import("Hub.zig");
const Job = @import("Job.zig");
const log = @import("log.zig");
const placing = @import("placing.zig");
const stats = @import("stats.zig");
const Trash = @import("Trash.zig");
const trashing = @import("trashing.zig");
const usage = @import("usage.zig");

const Finisher = @This();
const Allocator = std.mem.Allocator;
const Io = std.Io;

const failure_max_bytes = 8192;

/// The folders it works with.
pub const Dirs = struct {
    state: Io.Dir,
    clients: Io.Dir,
    jobs: Io.Dir,
};

/// A render to put in place.
const Placing = struct {
    id: []const u8,
    temp: []const u8,
    finish: Finish,
    render_s: f64,
    /// It was moved before, to an output that the user changed meanwhile.
    is_counted: bool,
    /// Trashing the old output trashes a source.
    replaces_source: bool,
    outcome: placing.Outcome = .gone,
};

const Trashing = struct {
    item: Trash.Item,
    ok: bool = false,
};

const Work = union(enum) { place: Placing, trash: Trashing };

gpa: Allocator,
thread: ?std.Thread = null,
/// Has everything `work` points to.
arena: std.heap.ArenaAllocator.State = .init,
work: Work = undefined,
state_dir: Io.Dir = undefined,
done: std.atomic.Value(bool) = .init(false),
trash_checked_ms: ?i64 = null,
/// Nothing is trashed before this, set by the first `poll`.
trash_from_ms: ?i64 = null,

/// Nothing to do yet.
pub fn init(gpa: Allocator) Finisher {
    return .{ .gpa = gpa };
}

/// Waits for what it's doing and applies it. Call it before the queue is saved for the last time.
pub fn stop(f: *Finisher, io: Io, hub: *Hub, dirs: Dirs) void {
    if (f.thread != null) f.end(io, hub, dirs);
}

/// Call every tick, after the client files were read and everything that ends renders.
pub fn poll(f: *Finisher, io: Io, hub: *Hub, dirs: Dirs, now_ms: i64) void {
    if (f.trash_from_ms == null) f.trash_from_ms = now_ms + constants.trash_start_ms;
    for (hub.queue.jobs.items) |*job| noteTimes(job, now_ms);
    if (f.thread != null) {
        if (!f.done.load(.acquire)) return;
        f.end(io, hub, dirs);
    }
    dropSeen(hub);
    f.next(io, hub, dirs, now_ms) catch |e| log.err("cannot finish renders: {t}", .{e});
}

fn noteTimes(job: *Job, now_ms: i64) void {
    switch (job.state) {
        .rendering, .paused => job.started_ms = job.started_ms orelse now_ms,
        .downloading, .done => job.ended_ms = job.ended_ms orelse now_ms,
        // A retry may only have to move it.
        .failed => {},
        else => {
            job.started_ms = null;
            job.ended_ms = null;
        },
    }
}

/// A finished job only stays for its owner to show it.
fn dropSeen(hub: *Hub) void {
    var i = hub.queue.jobs.items.len;
    while (i > 0) {
        i -= 1;
        const job = &hub.queue.jobs.items[i];
        if (job.finished == null or hub.clients.isAlive(job.owner)) continue;
        hub.queue.remove(hub.gpa, i);
        hub.queue_dirty = true;
    }
}

fn next(f: *Finisher, io: Io, hub: *Hub, dirs: Dirs, now_ms: i64) !void {
    for (hub.queue.jobs.items) |*job| {
        // Whoever holds it may be changing where it goes.
        if (job.needsFinishing() and job.held_by == null) return f.startPlacing(io, hub, dirs, job);
    }
    if (now_ms < f.trash_from_ms.?) return;
    if (f.trash_checked_ms) |last| if (now_ms - last < constants.trash_check_ms) return;
    f.trash_checked_ms = now_ms;
    try f.startTrashing(io, hub, dirs);
}

fn startPlacing(f: *Finisher, io: Io, hub: *Hub, dirs: Dirs, job: *Job) !void {
    var arena = std.heap.ArenaAllocator.init(f.gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const finish = try finishOf(a, job);
    const key = try file_key.of(a, finish.output);
    const rendered_ms = (job.ended_ms orelse 0) - (job.started_ms orelse job.ended_ms orelse 0);
    const work: Work = .{ .place = .{
        .id = try a.dupe(u8, job.id),
        .temp = try a.dupe(u8, job.temp),
        .finish = finish,
        .render_s = @as(f64, @floatFromInt(rendered_ms)) / std.time.ms_per_s,
        .is_counted = job.is_counted,
        .replaces_source = try finish.reads(a, key) or try hub.trash.find(f.gpa, finish.output) != null,
    } };
    try f.start(io, dirs, arena, work);
}

/// Starts with the first source that is free, the others get their turn with the next calls.
fn startTrashing(f: *Finisher, io: Io, hub: *Hub, dirs: Dirs) !void {
    var i: usize = 0;
    while (i < hub.trash.items.items.len) {
        const item = hub.trash.items.items[i];
        var arena = std.heap.ArenaAllocator.init(f.gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        switch (check(io, item)) {
            .unchanged => {},
            .away => {
                arena.deinit();
                i += 1;
                continue;
            },
            .changed => {
                log.info("not trashing {s}, it's gone or changed", .{item.path});
                arena.deinit();
                hub.trash.drop(f.gpa, i);
                continue;
            },
        }
        if (try usage.isNeeded(a, io, hub, dirs.state, dirs.clients, try file_key.of(a, item.path))) {
            arena.deinit();
            i += 1;
            continue;
        }
        var copy = item;
        copy.path = try a.dupe(u8, item.path);
        copy.tool = try a.dupe(u8, item.tool);
        return f.start(io, dirs, arena, .{ .trash = .{ .item = copy } });
    }
}

/// Takes over `arena`, which is copied, so nothing may be allocated from it after that.
fn start(f: *Finisher, io: Io, dirs: Dirs, arena: std.heap.ArenaAllocator, work: Work) !void {
    f.work = work;
    f.state_dir = dirs.state;
    f.done.store(false, .monotonic);
    f.thread = try std.Thread.spawn(.{}, run, .{ f, io });
    f.arena = arena.state;
}

fn run(f: *Finisher, io: Io) void {
    switch (f.work) {
        .place => |*p| {
            p.outcome = placing.place(f.gpa, io, p.temp, p.finish.output, p.finish.trash);
            if (p.outcome == .placed and !p.is_counted) stats.countRender(f.gpa, io, f.state_dir, .{
                .sources = p.finish.sources,
                .output_size = p.outcome.placed.size,
                .output_duration_s = p.finish.duration_s,
                .render_s = p.render_s,
            }, if (p.outcome.placed.trashed and p.replaces_source) p.finish.output else null);
        },
        .trash => |*t| {
            t.ok = trashing.trash(f.gpa, io, t.item.tool, t.item.path);
            if (t.ok) stats.countTrashed(f.gpa, io, f.state_dir, t.item.path);
        },
    }
    f.done.store(true, .release);
}

fn end(f: *Finisher, io: Io, hub: *Hub, dirs: Dirs) void {
    f.thread.?.join();
    f.thread = null;
    defer {
        f.arena.promote(f.gpa).deinit();
        f.arena = .init;
    }
    const result = switch (f.work) {
        .place => |p| f.endPlacing(io, hub, dirs, p),
        .trash => |t| f.endTrashing(hub, t),
    };
    result catch |e| log.err("cannot finish renders: {t}", .{e});
}

fn endTrashing(f: *Finisher, hub: *Hub, t: Trashing) Allocator.Error!void {
    if (try hub.trash.find(f.gpa, t.item.path)) |index| hub.trash.drop(f.gpa, index);
    try hub.trash.note(f.gpa, t.item.path, t.ok, t.item.owner);
    // The next one doesn't have to wait.
    f.trash_checked_ms = null;
}

fn endPlacing(f: *Finisher, io: Io, hub: *Hub, dirs: Dirs, p: Placing) !void {
    const index = hub.queue.find(p.id) orelse return;
    const job = &hub.queue.jobs.items[index];
    if (!job.needsFinishing()) return;
    hub.queue_dirty = true;
    const size = switch (p.outcome) {
        .placed => |placed| placed.size,
        .was_there => |size| size,
        .gone => return fail(hub, io, dirs, job, constants.gone_error, p, error.FileNotFound),
        .stuck => |e| return fail(hub, io, dirs, job, constants.move_error, p, e),
    };
    if (p.outcome == .placed and p.outcome.placed.trashed) {
        if (try hub.trash.find(f.gpa, p.finish.output)) |old| hub.trash.drop(f.gpa, old);
    }
    job.is_counted = true;
    var arena: std.heap.ArenaAllocator = .init(f.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const finish = try finishOf(a, job);
    if (!std.mem.eql(u8, finish.output, p.finish.output)) {
        log.info("job {s}: goes to {s} now", .{ job.id, finish.output });
        return job.setTemp(f.gpa, p.finish.output);
    }
    log.info("job {s}: finished", .{job.id});
    job.finished = .{ .output_size = size, .render_s = p.render_s };
    // Something else may have made an output that was already there, its source stays then.
    if (p.outcome == .was_there or !finish.trash_sources) return;
    const tool = finish.trash orelse return;
    const output_key = try file_key.of(a, finish.output);
    for (finish.sources) |source| {
        if (file_key.isUrl(source.path) or std.mem.eql(u8, try file_key.of(a, source.path), output_key)) continue;
        const info = Io.Dir.cwd().statFile(io, source.path, .{}) catch continue;
        const mtime_s = info.mtime.toSeconds();
        if (source.mtime_s) |known| if (known != mtime_s or source.size != info.size) continue;
        try hub.trash.add(f.gpa, .{ .path = source.path, .tool = tool, .size = info.size, .mtime_s = mtime_s, .owner = job.owner });
    }
    f.trash_checked_ms = null;
}

fn fail(hub: *Hub, io: Io, dirs: Dirs, job: *Job, reason: []const u8, p: Placing, e: anyerror) Allocator.Error!void {
    log.warn("job {s}: cannot move {s} to {s}: {t}", .{ job.id, p.temp, p.finish.output, e });
    job.state = .failed;
    try job.setError(hub.gpa, reason);
    var buffer: [failure_max_bytes]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, "cannot move {s} to {s}: {t}", .{ p.temp, p.finish.output, e }) catch "cannot move the output";
    hub.report(io, dirs.jobs, job.id, .{ .state = .failed, .device = job.running_on orelse "", .error_text = reason, .log = text });
}

fn finishOf(arena: Allocator, job: *const Job) Allocator.Error!Finish {
    var diag: fields.Diagnostic = .{};
    return Finish.parse(arena, job.finish.?, &diag) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => unreachable, // `Job` only takes one that parses
    };
}

const Fate = enum { unchanged, changed, away };

fn check(io: Io, item: Trash.Item) Fate {
    const cwd = Io.Dir.cwd();
    const info = cwd.statFile(io, item.path, .{}) catch {
        // A drive that isn't there right now.
        const folder = Io.Dir.path.dirname(item.path) orelse return .changed;
        return if (cwd.access(io, folder, .{})) |_| .changed else |_| .away;
    };
    return if (info.size == item.size and info.mtime.toSeconds() == item.mtime_s) .unchanged else .changed;
}

const Rig = struct {
    gpa: Allocator = std.testing.allocator,
    io: Io = std.testing.io,
    hub: Hub,
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    finisher: Finisher,
    now_ms: i64 = 0,

    fn init() !Rig {
        const gpa = std.testing.allocator;
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var finisher: Finisher = .init(gpa);
        finisher.trash_from_ms = 0;
        return .{ .hub = Hub.init(gpa, false), .tmp = tmp, .root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa), .finisher = finisher };
    }

    fn deinit(rig: *Rig) void {
        rig.finisher.stop(rig.io, &rig.hub, rig.dirs());
        rig.gpa.free(rig.root);
        rig.tmp.cleanup();
        rig.hub.deinit();
    }

    fn dirs(rig: *Rig) Dirs {
        return .{ .state = rig.tmp.dir, .clients = rig.tmp.dir, .jobs = rig.tmp.dir };
    }

    /// A done job that reads `in` and goes to `output`, both inside the folder.
    fn add(rig: *Rig, id: []const u8, output: []const u8) !void {
        const text = try std.fmt.allocPrint(rig.gpa,
            \\{{"type":"submit","version":1,"client":7,"id":"{s}","owner":7,"args":[],"input":{{"path":"{s}/in"}},"temp":"{s}/{s}.tmp","reads":"{s}/in","writes":"{s}/{s}",
            \\"finish":{{"output":"{s}/{s}","trash":"rm","trash_sources":true,"sources":[{{"path":"{s}/in","size":1000,"duration":9}}],"duration":2}}}}
        , .{ id, rig.root, rig.root, id, rig.root, rig.root, output, rig.root, output, rig.root });
        defer rig.gpa.free(text);
        try rig.hub.handleText(text);
        rig.hub.queue.jobs.items[rig.hub.queue.find(id).?].state = .done;
        const temp = try std.fmt.allocPrint(rig.gpa, "{s}.tmp", .{id});
        defer rig.gpa.free(temp);
        try rig.write(temp, id);
    }

    fn write(rig: *Rig, name: []const u8, text: []const u8) !void {
        try rig.tmp.dir.writeFile(rig.io, .{ .sub_path = name, .data = text });
    }

    fn has(rig: *Rig, name: []const u8) bool {
        return if (rig.tmp.dir.statFile(rig.io, name, .{})) |_| true else |_| false;
    }

    fn content(rig: *Rig, name: []const u8, buf: []u8) ![]u8 {
        return rig.tmp.dir.readFile(rig.io, name, buf);
    }

    /// Ticks until it has nothing to do.
    fn settle(rig: *Rig) !void {
        for (0..2000) |_| {
            rig.now_ms += constants.trash_check_ms;
            rig.finisher.poll(rig.io, &rig.hub, rig.dirs(), rig.now_ms);
            if (rig.finisher.thread == null) return;
            try rig.io.sleep(.fromMilliseconds(5), .awake);
        }
        return error.Timeout;
    }

    fn job(rig: *Rig, id: []const u8) *Job {
        return &rig.hub.queue.jobs.items[rig.hub.queue.find(id).?];
    }

    fn join(rig: *Rig, client: u32, uses: []const u8) !void {
        var name: [16]u8 = undefined;
        try rig.write(try std.fmt.bufPrint(&name, "{d}", .{client}), uses);
        try rig.hub.clients.alive.append(rig.gpa, client);
    }
};

const has_rm = @import("builtin").os.tag != .windows and @import("builtin").os.tag != .macos;

test "a done render is moved, counted and its source trashed with no player open" {
    if (!has_rm) return error.SkipZigTest;
    var rig = try Rig.init();
    defer rig.deinit();
    try rig.write("in", "source");
    try rig.add("a", "out");
    try rig.settle();
    try std.testing.expect(rig.hub.queue.isEmpty());
    var buf: [1024]u8 = undefined;
    try std.testing.expectEqualStrings("a", try rig.content("out", &buf));
    try std.testing.expect(!rig.has("a.tmp") and !rig.has("in"));
    try std.testing.expect(rig.hub.trash.trashed.items[0].ok);
    const counted = try rig.content(constants.stats_name, &buf);
    try std.testing.expect(std.mem.find(u8, counted, "\"trashed\":{\"after_render\":{\"input_size\":1000,\"input_duration\":9,\"output_size\":1,\"output_duration\":2,") != null);
}

test "the owner gets to show a finished render, and the source waits until nobody uses it" {
    if (!has_rm) return error.SkipZigTest;
    var rig = try Rig.init();
    defer rig.deinit();
    try rig.write("in", "source");
    const uses = try std.fmt.allocPrint(rig.gpa, "{{\"uses\":[\"{s}/in\"]}}", .{rig.root});
    defer rig.gpa.free(uses);
    try rig.join(7, uses);
    try rig.add("a", "out");
    try rig.settle();
    try std.testing.expectEqual(1, rig.job("a").finished.?.output_size);
    try std.testing.expect(rig.has("in") and rig.hub.trash.items.items.len == 1);
    // The player that only watches needs it too.
    try rig.join(8, uses);
    try rig.write("7", "{\"uses\":[]}");
    try rig.hub.handleText("{\"type\":\"ack\",\"version\":1,\"client\":7,\"id\":\"a\"}");
    try rig.settle();
    try std.testing.expect(rig.hub.queue.isEmpty() and rig.has("in"));
    _ = rig.hub.clients.alive.pop();
    try rig.settle();
    try std.testing.expect(!rig.has("in") and rig.hub.trash.items.items.len == 0);
}

test "a source another render reads stays until that one is finished, or for good when it's kept" {
    if (!has_rm) return error.SkipZigTest;
    var rig = try Rig.init();
    defer rig.deinit();
    try rig.write("in", "source");
    try rig.add("a", "out");
    try rig.add("b", "other");
    rig.job("b").state = .failed;
    try rig.settle();
    try std.testing.expect(rig.has("out") and rig.has("in"));
    const keep = try std.fmt.allocPrint(rig.gpa, "{{\"type\":\"keep\",\"version\":1,\"client\":7,\"path\":\"{s}/in\"}}", .{rig.root});
    defer rig.gpa.free(keep);
    try rig.hub.handleText(keep);
    try rig.hub.handleText("{\"type\":\"cancel\",\"version\":1,\"client\":7,\"id\":\"b\"}");
    try rig.settle();
    try std.testing.expect(rig.has("in") and rig.hub.trash.items.items.len == 0);
}

test "a source that changed after the render isn't trashed" {
    if (!has_rm) return error.SkipZigTest;
    var rig = try Rig.init();
    defer rig.deinit();
    try rig.write("in", "source");
    try rig.join(7, "older Tachytome");
    try rig.add("a", "out");
    try rig.settle();
    try rig.write("in", "another source");
    rig.hub.clients.alive.clearRetainingCapacity();
    try rig.settle();
    try std.testing.expect(rig.has("in") and rig.hub.trash.items.items.len == 0);
}

test "nothing is trashed right after the start, players that run have to say what they use first" {
    if (!has_rm) return error.SkipZigTest;
    var rig = try Rig.init();
    defer rig.deinit();
    rig.finisher.trash_from_ms = null;
    try rig.write("in", "source");
    try rig.add("a", "out");
    try rig.settle();
    try std.testing.expect(rig.has("out") and rig.has("in"));
    rig.now_ms += constants.trash_start_ms;
    try rig.settle();
    try std.testing.expect(!rig.has("in"));
}

test "a render that replaces its own source trashes that first and counts it" {
    if (!has_rm) return error.SkipZigTest;
    var rig = try Rig.init();
    defer rig.deinit();
    try rig.write("in", "source");
    try rig.add("a", "in");
    try rig.settle();
    var buf: [1024]u8 = undefined;
    try std.testing.expectEqualStrings("a", try rig.content("in", &buf));
    try std.testing.expectEqual(0, rig.hub.trash.trashed.items.len);
    try std.testing.expect(std.mem.find(u8, try rig.content(constants.stats_name, &buf), "\"trashed\":{\"after_render\":{\"input_size\":1000,") != null);
}

test "a render that can't be moved fails, keeps its file, and a retry only moves it" {
    var rig = try Rig.init();
    defer rig.deinit();
    try rig.write("in", "source");
    try rig.add("a", "folder/out");
    try rig.settle();
    try std.testing.expectEqual(.failed, rig.job("a").state);
    try std.testing.expectEqualStrings(constants.move_error, rig.job("a").error_text.?);
    try std.testing.expect(rig.has("a.tmp") and rig.has("in") and rig.has("a.json"));
    try rig.tmp.dir.createDir(rig.io, "folder", .default_dir);
    try rig.hub.handleText("{\"type\":\"retry\",\"version\":1,\"client\":7,\"id\":\"a\"}");
    try std.testing.expectEqual(.done, rig.job("a").state);
    try rig.settle();
    try std.testing.expect(rig.has("folder/out") and !rig.has("a.tmp"));
}

test "cancelling a render that couldn't be moved keeps its file" {
    var rig = try Rig.init();
    defer rig.deinit();
    try rig.add("a", "folder/out");
    try rig.settle();
    try rig.hub.handleText("{\"type\":\"cancel\",\"version\":1,\"client\":7,\"id\":\"a\"}");
    rig.hub.deleteLeftovers(rig.io);
    try std.testing.expect(rig.hub.queue.isEmpty() and rig.has("a.tmp"));
}

test "a render whose temp output is gone fails, one a dead daemon moved is finished and its source stays" {
    var rig = try Rig.init();
    defer rig.deinit();
    try rig.write("in", "source");
    try rig.add("a", "out");
    try rig.tmp.dir.deleteFile(rig.io, "a.tmp");
    try rig.settle();
    try std.testing.expectEqualStrings(constants.gone_error, rig.job("a").error_text.?);
    try rig.add("b", "moved");
    try rig.tmp.dir.rename("b.tmp", rig.tmp.dir, "moved", rig.io);
    try rig.settle();
    try std.testing.expect(rig.hub.queue.find("b") == null);
    try std.testing.expect(rig.has("in") and !rig.has(constants.stats_name));
}

test "a render waits while it's edited and follows an output that changed" {
    var rig = try Rig.init();
    defer rig.deinit();
    try rig.join(7, "{\"uses\":[]}");
    try rig.add("a", "out");
    try rig.hub.handleText("{\"type\":\"hold\",\"version\":1,\"client\":7,\"id\":\"a\"}");
    try rig.settle();
    try std.testing.expect(rig.has("a.tmp"));
    try rig.hub.handleText("{\"type\":\"unhold\",\"version\":1,\"client\":7,\"id\":\"a\"}");
    rig.finisher.poll(rig.io, &rig.hub, rig.dirs(), 0);
    // It's being moved to the old one right now.
    const moved = try std.fmt.allocPrint(rig.gpa, "{{\"type\":\"settings\",\"version\":1,\"client\":7,\"id\":\"a\",\"settings\":{{}},\"finish\":{{\"output\":\"{s}/new\",\"sources\":[]}}}}", .{rig.root});
    defer rig.gpa.free(moved);
    try rig.hub.handleText(moved);
    try rig.settle();
    try std.testing.expect(rig.has("new") and !rig.has("out") and !rig.has("a.tmp"));
    try std.testing.expect(rig.job("a").finished != null);
}

test "the render time is counted from the first tick it ran to the first it didn't" {
    var rig = try Rig.init();
    defer rig.deinit();
    try rig.join(7, "{\"uses\":[]}");
    try rig.add("a", "out");
    rig.job("a").state = .rendering;
    for ([_]i64{ 1000, 2000 }) |now_ms| rig.finisher.poll(rig.io, &rig.hub, rig.dirs(), now_ms);
    rig.job("a").state = .done;
    rig.now_ms = 3500 - constants.trash_check_ms;
    try rig.settle();
    try std.testing.expectEqual(2.5, rig.job("a").finished.?.render_s);
}
