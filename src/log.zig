//! The logger, the only global. Lines go to stderr and, once `attachFile` is called, to `daemon.log`.

const std = @import("std");
const constants = @import("constants.zig");

const Io = std.Io;

/// Severity shown in each line.
pub const Level = enum { info, warn, err };

/// No line is longer, with its newline.
pub const line_max = 1024;

var io_handle: ?Io = null;
var log_dir: ?Io.Dir = null;
var file: ?Io.File = null;
var file_len: u64 = 0;
var mutex: Io.Mutex = .init;
var to_stderr = true;

/// Starts logging, to stderr too when `stderr` is set; a daemon Tachytome started would write into mpv's terminal.
pub fn init(io: Io, stderr: bool) void {
    io_handle = io;
    to_stderr = stderr;
}

/// Appends to `daemon.log` in `dir`, rotating it to `daemon.log.1` whenever it passes the cap.
/// Call only while holding the daemon lock, so two daemons never rotate at once. `dir` must outlive the logger.
pub fn attachFile(dir: Io.Dir) !void {
    const io = io_handle.?;
    if (dir.statFile(io, constants.log_name, .{})) |stat| {
        if (stat.size > constants.log_max_bytes) try dir.rename(constants.log_name, dir, constants.log_old_name, io);
    } else |e| switch (e) {
        error.FileNotFound => {},
        else => return e,
    }
    try open(io, dir);
    log_dir = dir;
}

fn open(io: Io, dir: Io.Dir) !void {
    const log_file = try dir.createFile(io, constants.log_name, .{ .truncate = false });
    errdefer log_file.close(io);
    file_len = try log_file.length(io);
    file = log_file;
}

fn rotate(io: Io) void {
    const dir = log_dir orelse return;
    if (file) |f| f.close(io);
    file = null;
    dir.rename(constants.log_name, dir, constants.log_old_name, io) catch {};
    open(io, dir) catch {};
}

/// Closes the log file.
pub fn deinit() void {
    const io = io_handle orelse return;
    if (file) |f| f.close(io);
    file = null;
    log_dir = null;
}

/// Logs a line at info level.
pub fn info(comptime fmt: []const u8, args: anytype) void {
    write(.info, fmt, args);
}

/// Logs a line at warn level.
pub fn warn(comptime fmt: []const u8, args: anytype) void {
    write(.warn, fmt, args);
}

/// Logs a line at err level.
pub fn err(comptime fmt: []const u8, args: anytype) void {
    write(.err, fmt, args);
}

fn write(level: Level, comptime fmt: []const u8, args: anytype) void {
    const io = io_handle orelse return;
    var buf: [line_max]u8 = undefined;
    const now = Io.Clock.real.now(io).toSeconds();
    const line = formatLine(&buf, now, level, fmt, args);
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    // A logger that cannot write has nowhere to report it, so write errors are dropped.
    if (to_stderr) Io.File.stderr().writeStreamingAll(io, line) catch {};
    if (file) |f| {
        f.writePositionalAll(io, line, file_len) catch return;
        file_len += line.len;
        if (file_len > constants.log_max_bytes) rotate(io);
    }
}

/// Formats `YYYY-MM-DD HH:MM:SS level message` plus a newline, in UTC. Too long lines are cut.
pub fn formatLine(buf: []u8, unix_seconds: i64, level: Level, comptime fmt: []const u8, args: anytype) []const u8 {
    const secs: u64 = @intCast(@max(unix_seconds, 0));
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = secs };
    const month_day = epoch.getEpochDay().calculateYearDay().calculateMonthDay();
    const day_secs = epoch.getDaySeconds();
    var w: Io.Writer = .fixed(buf[0 .. buf.len - 1]);
    w.print("{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2} {s} ", .{
        epoch.getEpochDay().calculateYearDay().year,
        month_day.month.numeric(),
        month_day.day_index + 1,
        day_secs.getHoursIntoDay(),
        day_secs.getMinutesIntoHour(),
        day_secs.getSecondsIntoMinute(),
        @tagName(level),
    }) catch {};
    w.print(fmt, args) catch {};
    const len = w.buffered().len;
    buf[len] = '\n';
    return buf[0 .. len + 1];
}

test "formatLine writes the date, level and message" {
    var buf: [128]u8 = undefined;
    const line = formatLine(&buf, 1_700_000_000, .warn, "port {d}", .{@as(u16, 23800)});
    try std.testing.expectEqualStrings("2023-11-14 22:13:20 warn port 23800\n", line);
}

test "formatLine cuts a line that is too long and keeps the newline" {
    var buf: [40]u8 = undefined;
    const filler: [100]u8 = @splat('x');
    const line = formatLine(&buf, 0, .info, "{s}", .{&filler});
    try std.testing.expectEqual(@as(usize, 40), line.len);
    try std.testing.expectEqual(@as(u8, '\n'), line[39]);
    try std.testing.expectEqualStrings("1970-01-01 00:00:00 info ", line[0..25]);
}

test "the log rotates once it passes the cap while running" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const full = try gpa.alloc(u8, constants.log_max_bytes);
    defer gpa.free(full);
    @memset(full, 'x');
    try tmp.dir.writeFile(io, .{ .sub_path = constants.log_name, .data = full });
    init(io, true);
    defer io_handle = null;
    try attachFile(tmp.dir);
    defer deinit();
    info("over the cap", .{});
    info("fresh", .{});
    const old = try tmp.dir.readFileAlloc(io, constants.log_old_name, gpa, .limited(2 * constants.log_max_bytes));
    defer gpa.free(old);
    try std.testing.expect(std.mem.endsWith(u8, old, "info over the cap\n"));
    var buf: [256]u8 = undefined;
    try std.testing.expect(std.mem.endsWith(u8, try tmp.dir.readFile(io, constants.log_name, &buf), "info fresh\n"));
}
