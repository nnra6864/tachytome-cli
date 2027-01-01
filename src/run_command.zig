//! Runs a program and keeps what it prints. Blocks until it ends, so it belongs on its own thread.

const std = @import("std");
const builtin = @import("builtin");
const constants = @import("constants.zig");
const log = @import("log.zig");
const os_process = @import("os_process.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

const read_reserve_bytes = 4096;

/// When a command is given up.
pub const Limits = struct {
    /// Null waits for as long as it takes.
    timeout_s: ?i64 = null,
    /// For stdout and stderr each.
    output_max_bytes: usize = constants.probe_output_max_bytes,
};

/// Like `std.process.run` with a limit on the whole command, but it also looks at `stop` every
/// `constants.probe_stop_check_ms` and kills the command when it is set or the time is up.
/// The caller frees stdout and stderr. POSIX puts it in its own process group, a Ctrl+C is meant for the daemon.
pub fn run(gpa: Allocator, io: Io, argv: []const []const u8, limits: Limits, stop: *const std.atomic.Value(bool)) !std.process.RunResult {
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .create_no_window = true,
        .pgid = if (builtin.os.tag == .windows) null else 0,
    });
    defer child.kill(io);
    errdefer if (child.id != null) killAll(&child) catch |e| log.warn("cannot kill {s}: {t}", .{ argv[0], e });
    var buffer: Io.File.MultiReader.Buffer(2) = undefined;
    var multi: Io.File.MultiReader = undefined;
    multi.init(gpa, io, buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer multi.deinit();
    const end_ms = if (limits.timeout_s) |timeout_s| Io.Clock.awake.now(io).toMilliseconds() + timeout_s * 1000 else null;
    while (true) {
        if (stop.load(.monotonic)) return error.Stopped;
        const left_ms = if (end_ms) |ms| ms - Io.Clock.awake.now(io).toMilliseconds() else constants.probe_stop_check_ms;
        if (left_ms <= 0) return error.Timeout;
        const step: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(@min(left_ms, constants.probe_stop_check_ms)), .clock = .awake } };
        multi.fill(read_reserve_bytes, step) catch |e| switch (e) {
            error.EndOfStream => break,
            error.Timeout => continue,
            else => return e,
        };
        for (0..2) |i| {
            if (multi.reader(i).buffered().len > limits.output_max_bytes) return error.StreamTooLong;
        }
    }
    try multi.checkAnyError();
    const term = try child.wait(io);
    const stdout = try multi.toOwnedSlice(0);
    errdefer gpa.free(stdout);
    return .{ .term = term, .stdout = stdout, .stderr = try multi.toOwnedSlice(1) };
}

/// Also what it started itself, like the ffmpeg of yt-dlp. Windows only ends the command.
fn killAll(child: *const std.process.Child) !void {
    if (builtin.os.tag == .windows) return os_process.act(child, .kill);
    try std.posix.kill(-child.id.?, .KILL);
}

test "a stop kills what a command started too" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    var stop: std.atomic.Value(bool) = .init(false);
    try std.testing.expectError(error.Timeout, run(std.testing.allocator, io, &.{ "sh", "-c", "(sleep 2; echo > \"$1/late\") & wait", "sh", path }, .{ .timeout_s = 1 }, &stop));
    try io.sleep(.fromMilliseconds(1500), .awake);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "late", .{}));
}

test "a stop kills a command that hangs instead of waiting for its timeout" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var stop: std.atomic.Value(bool) = .init(false);
    const Stopper = struct {
        fn run(flag: *std.atomic.Value(bool), thread_io: Io) void {
            thread_io.sleep(.fromMilliseconds(300), .awake) catch {};
            flag.store(true, .monotonic);
        }
    };
    const started = Io.Clock.awake.now(io).toMilliseconds();
    const thread = try std.Thread.spawn(.{}, Stopper.run, .{ &stop, io });
    defer thread.join();
    try std.testing.expectError(error.Stopped, run(gpa, io, &.{ "sleep", "30" }, .{ .timeout_s = 30 }, &stop));
    try std.testing.expect(Io.Clock.awake.now(io).toMilliseconds() - started < 5000);
}

test "a command past its time is killed" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var stop: std.atomic.Value(bool) = .init(false);
    try std.testing.expectError(error.Timeout, run(std.testing.allocator, std.testing.io, &.{ "sleep", "30" }, .{ .timeout_s = 1 }, &stop));
}

test "a command's output is returned" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var stop: std.atomic.Value(bool) = .init(false);
    const result = try run(gpa, std.testing.io, &.{ "sh", "-c", "echo out; echo err >&2" }, .{ .timeout_s = 5 }, &stop);
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    try std.testing.expect(result.term.success());
    try std.testing.expectEqualStrings("out\n", result.stdout);
    try std.testing.expectEqualStrings("err\n", result.stderr);
}
