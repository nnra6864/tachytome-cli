//! One ffmpeg run on this machine. A thread reads its stdout and stderr until both end, then waits for it,
//! so the main loop never blocks on ffmpeg. The loop takes progress blocks with `takeProgress` and the result
//! once `isDone`. Lives on the heap, the thread holds a pointer to it.

const std = @import("std");
const builtin = @import("builtin");
const constants = @import("constants.zig");
const log = @import("log.zig");
const os_process = @import("os_process.zig");
const Progress = @import("Progress.zig");
const StderrTail = @import("StderrTail.zig");

const Render = @This();
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Child = std.process.Child;

const read_chunk_bytes = 4096;
const stdout_index = 0;
const stderr_index = 1;

/// How the run ended.
pub const Outcome = union(enum) {
    /// The child was waited for, with this result.
    term: Child.Term,
    /// Waiting for the child failed.
    lost: anyerror,
};

gpa: Allocator,
io: Io,
child: Child,
pid: u32,
thread: std.Thread = undefined,
joined: bool = false,
paused: bool = false,
mutex: Io.Mutex = .init,
// Under `mutex`: set by the thread just before it waits, from then on the pid may be reused.
reaping: bool = false,
// Under `mutex`: a block the loop has not taken yet.
fresh: bool = false,
shared: [constants.progress_block_max_bytes]u8 = undefined,
shared_len: usize = 0,
// Only the thread touches these until `done`.
progress: Progress = .{},
tail: StderrTail = .{},
outcome: Outcome = .{ .term = .{ .unknown = 0 } },
done: std.atomic.Value(bool) = .init(false),

/// Starts `argv` in the folder `cwd` (null for the daemon's) with stdout and stderr piped and no console
/// window, and its reading thread.
/// POSIX puts it in its own process group, so a Ctrl+C meant for the daemon doesn't reach it.
pub fn start(gpa: Allocator, io: Io, argv: []const []const u8, cwd: ?[]const u8) !*Render {
    const r = try gpa.create(Render);
    errdefer gpa.destroy(r);
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .cwd = if (cwd) |path| .{ .path = path } else .inherit,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .create_no_window = true,
        .pgid = if (builtin.os.tag == .windows) null else 0,
    });
    errdefer child.kill(io);
    r.* = .{ .gpa = gpa, .io = io, .child = child, .pid = os_process.pidOf(&child) };
    r.thread = try std.Thread.spawn(.{}, work, .{r});
    return r;
}

/// Waits for the thread, which ends soon after ffmpeg does. `outcome` and `tail` are final after it.
pub fn wait(r: *Render) void {
    if (r.joined) return;
    r.thread.join();
    r.joined = true;
}

/// Waits for the thread and frees everything.
pub fn destroy(r: *Render) void {
    r.wait();
    r.gpa.destroy(r);
}

/// True once ffmpeg ended and was waited for, `outcome` and `tail` are then final.
pub fn isDone(r: *const Render) bool {
    return r.done.load(.acquire);
}

/// Copies a progress block that arrived since the last call into `buf`, null when none did.
pub fn takeProgress(r: *Render, buf: *[constants.progress_block_max_bytes]u8) ?[]const u8 {
    r.mutex.lockUncancelable(r.io);
    defer r.mutex.unlock(r.io);
    if (!r.fresh) return null;
    r.fresh = false;
    @memcpy(buf[0..r.shared_len], r.shared[0..r.shared_len]);
    return buf[0..r.shared_len];
}

/// Pauses, resumes or kills ffmpeg. Does nothing once it has ended, false then.
pub fn act(r: *Render, action: os_process.Action) !bool {
    r.mutex.lockUncancelable(r.io);
    defer r.mutex.unlock(r.io);
    if (r.reaping) return false;
    try os_process.act(&r.child, action);
    switch (action) {
        .pause => r.paused = true,
        .@"resume" => r.paused = false,
        .kill => {},
    }
    return true;
}

fn work(r: *Render) void {
    r.read();
    {
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        r.reaping = true;
    }
    r.outcome = if (r.child.wait(r.io)) |term| .{ .term = term } else |e| .{ .lost = e };
    r.done.store(true, .release);
}

fn read(r: *Render) void {
    var buffer: Io.File.MultiReader.Buffer(2) = undefined;
    var multi: Io.File.MultiReader = undefined;
    multi.init(r.gpa, r.io, buffer.toStreams(), &.{ r.child.stdout.?, r.child.stderr.? });
    defer multi.deinit();
    const out = multi.reader(stdout_index);
    const err = multi.reader(stderr_index);
    while (true) {
        multi.fill(read_chunk_bytes, .none) catch |e| {
            if (e != error.EndOfStream) log.warn("ffmpeg {d}: reading its output stopped, {t}", .{ r.pid, e });
            return;
        };
        if (r.progress.feed(out.buffered())) r.publish();
        out.tossBuffered();
        r.tail.append(err.buffered());
        err.tossBuffered();
    }
}

fn publish(r: *Render) void {
    const text = r.progress.block().?;
    r.mutex.lockUncancelable(r.io);
    defer r.mutex.unlock(r.io);
    @memcpy(r.shared[0..text.len], text);
    r.shared_len = text.len;
    r.fresh = true;
}
