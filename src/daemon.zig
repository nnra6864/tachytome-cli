//! The daemon's life: lock, status beat, and a clean stop.

const std = @import("std");
const builtin = @import("builtin");
const constants = @import("constants.zig");
const log = @import("log.zig");
const signals = @import("signals.zig");
const state_dir = @import("state_dir.zig");
const status = @import("status.zig");

const Io = std.Io;

/// Runs the daemon until a stop is requested. Returns the exit code, 0 also when another daemon already runs.
pub fn run(init: std.process.Init) !u8 {
    const io = init.io;
    const state = try state_dir.resolve(init.gpa, builtin.os.tag, init.environ_map);
    defer init.gpa.free(state);
    const daemon_path = try std.fmt.allocPrint(init.gpa, "{s}{c}{s}", .{ state, Io.Dir.path.sep, constants.daemon_dir_name });
    defer init.gpa.free(daemon_path);
    try Io.Dir.cwd().createDirPath(io, daemon_path);
    var dir = try Io.Dir.cwd().openDir(io, daemon_path, .{});
    defer dir.close(io);

    const lock_file = try acquireLock(io, dir) orelse {
        log.info("already running", .{});
        return 0;
    };
    defer lock_file.close(io);

    try log.attachFile(dir);
    defer log.deinit();
    signals.install();
    log.info("started, pid {d}, state dir {s}", .{ processId(), state });
    beatLoop(io, dir);
    status.remove(io, dir) catch |e| log.warn("could not remove {s}: {t}", .{ constants.status_name, e });
    log.info("stopped", .{});
    signals.markFinished();
    return 0;
}

/// Takes the exclusive lock on `lock` in `dir`, the OS drops it when the process dies.
/// Returns null when another process holds it. The caller closes the file to release it.
pub fn acquireLock(io: Io, dir: Io.Dir) !?Io.File {
    const file = dir.createFile(io, constants.lock_name, .{
        .truncate = false,
        .lock = .exclusive,
        .lock_nonblocking = true,
    }) catch |e| switch (e) {
        error.WouldBlock => return null,
        else => return e,
    };
    return file;
}

fn beatLoop(io: Io, dir: Io.Dir) void {
    const pid = processId();
    var last_beat_ms: i64 = 0;
    var first = true;
    while (!signals.stopRequested()) {
        const now_ms = Io.Clock.awake.now(io).toMilliseconds();
        if (first or now_ms - last_beat_ms >= constants.beat_interval_s * 1000) {
            const unix = Io.Clock.real.now(io).toSeconds();
            status.write(io, dir, pid, unix) catch |e| log.warn("could not write {s}: {t}", .{ constants.status_name, e });
            last_beat_ms = now_ms;
            first = false;
        }
        io.sleep(.fromMilliseconds(constants.tick_ms), .awake) catch return;
    }
}

fn processId() u32 {
    return switch (builtin.os.tag) {
        .linux => @intCast(std.os.linux.getpid()),
        .windows => std.os.windows.GetCurrentProcessId(),
        else => @intCast(std.c.getpid()),
    };
}

test "a second lock on the same file is refused until the first is closed" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const first = (try acquireLock(io, tmp.dir)).?;
    try std.testing.expect(try acquireLock(io, tmp.dir) == null);
    first.close(io);
    const again = (try acquireLock(io, tmp.dir)).?;
    again.close(io);
}
