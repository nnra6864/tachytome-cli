//! The cuts made for jobs. The daemon deletes one when its job is over, gone or needs another one.

const std = @import("std");
const log = @import("log.zig");
const Queue = @import("Queue.zig");
const recovery = @import("recovery.zig");

const Cuts = @This();
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Every cut a job had at the last `sweep`.
paths: std.ArrayList([]u8) = .empty,

/// Frees the paths, the files stay.
pub fn deinit(cuts: *Cuts, gpa: Allocator) void {
    for (cuts.paths.items) |path| gpa.free(path);
    cuts.paths.deinit(gpa);
    cuts.* = undefined;
}

/// Learns the cuts in `q` and deletes those no unfinished job has any more. Call it on start and after every
/// change of the queue, before that is saved.
pub fn sweep(cuts: *Cuts, gpa: Allocator, io: Io, q: *Queue) Allocator.Error!void {
    for (q.jobs.items) |*job| {
        const cut = job.cut orelse continue;
        if (!cuts.has(cut.path)) {
            try cuts.paths.ensureUnusedCapacity(gpa, 1);
            cuts.paths.appendAssumeCapacity(try gpa.dupe(u8, cut.path));
        }
        if (job.state == .done or job.state == .failed) job.cut = null;
    }
    var i = cuts.paths.items.len;
    while (i > 0) {
        i -= 1;
        const path = cuts.paths.items[i];
        if (isUsed(q, path)) continue;
        log.info("deleting the cut {s}", .{path});
        recovery.deleteFile(io, path);
        gpa.free(path);
        _ = cuts.paths.swapRemove(i);
    }
}

fn has(cuts: *const Cuts, wanted: []const u8) bool {
    for (cuts.paths.items) |path| {
        if (std.mem.eql(u8, path, wanted)) return true;
    }
    return false;
}

fn isUsed(q: *const Queue, path: []const u8) bool {
    for (q.jobs.items) |job| {
        const cut = job.cut orelse continue;
        if (std.mem.eql(u8, cut.path, path)) return true;
    }
    return false;
}

test "a cut is deleted once its job is done, cancelled or lost it, and the input never is" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);
    var q: Queue = .{};
    defer q.deinit(gpa);
    for ([_][]const u8{ "done", "gone", "lost", "kept" }) |id| {
        const text = try std.fmt.allocPrint(gpa, "{{\"id\":\"{s}\",\"owner\":1,\"args\":[],\"input\":{{\"path\":\"{s}/in\"}},\"temp\":\"t\",\"settings\":{{}},\"cut_ext\":\".mkv\"}}", .{ id, dir });
        defer gpa.free(text);
        var job = try @import("test_util.zig").job(gpa, text);
        defer job.deinit(gpa);
        _ = try q.submit(gpa, &job, null);
        const path = try Io.Dir.path.join(gpa, &.{ dir, id });
        defer gpa.free(path);
        try q.jobs.items[q.jobs.items.len - 1].startCut(gpa, path);
        try tmp.dir.writeFile(io, .{ .sub_path = id, .data = "x" });
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "in", .data = "x" });
    var cuts: Cuts = .{};
    defer cuts.deinit(gpa);
    try cuts.sweep(gpa, io, &q);
    for ([_][]const u8{ "done", "gone", "lost", "kept" }) |name| _ = try tmp.dir.statFile(io, name, .{});
    q.jobs.items[0].state = .done;
    q.jobs.items[2].cut = null;
    _ = q.cancel(gpa, "gone");
    try cuts.sweep(gpa, io, &q);
    for ([_][]const u8{ "done", "gone", "lost" }) |name| try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, name, .{}));
    for ([_][]const u8{ "in", "kept" }) |name| _ = try tmp.dir.statFile(io, name, .{});
}
