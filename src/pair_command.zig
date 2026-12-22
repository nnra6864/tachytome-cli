//! `tachytome pair`: makes sure a daemon runs, asks it for a pairing window, prints the code and waits
//! for a host to pair (see "pairing.json" in doc/DESIGN.md).

const std = @import("std");
const builtin = @import("builtin");
const constants = @import("constants.zig");
const inbox = @import("inbox.zig");
const pairing_file = @import("pairing_file.zig");
const state_dir = @import("state_dir.zig");
const status = @import("status.zig");

const Io = std.Io;

/// Exit code when no host paired.
const failed_exit_code: u8 = 1;
const file_max_bytes = 4096;
/// The window is gone a moment after `until`, so a file that still shows it this long after is stale.
const until_slack_s: i64 = 2;

/// What `pairing.json` holds that this command needs.
pub const Snapshot = struct {
    code: ?[]const u8 = null,
    until: ?i64 = null,
    last: ?Last = null,

    pub const Last = struct {
        at: i64,
        name: []const u8,
        ok: bool,
        @"error": ?[]const u8 = null,
    };
};

/// What to do after reading `pairing.json`.
pub const Step = union(enum) {
    wait,
    window: struct { code: []const u8, seconds_left: i64 },
    paired: []const u8,
    failed: []const u8,
};

/// Decides from `snapshot` what this run, started at `start_s` (unix seconds), does next.
/// `seen_window` says an open window was shown before.
pub fn decide(snapshot: Snapshot, start_s: i64, now_s: i64, seen_window: bool) Step {
    if (snapshot.last) |last| {
        if (last.at >= start_s) {
            if (last.ok) return .{ .paired = last.name };
            return .{ .failed = last.@"error" orelse "failed" };
        }
    }
    const code = snapshot.code orelse return if (seen_window) .{ .failed = "expired" } else .wait;
    const until = snapshot.until orelse return .wait;
    if (now_s > until + until_slack_s) return .{ .failed = "expired" };
    return .{ .window = .{ .code = code, .seconds_left = @max(until - now_s, 0) } };
}

/// Runs the command, returns the exit code.
pub fn run(init: std.process.Init) !u8 {
    const io = init.io;
    const gpa = init.gpa;
    const state = try state_dir.resolve(gpa, builtin.os.tag, init.environ_map);
    defer gpa.free(state);
    const daemon_path = try std.fmt.allocPrint(gpa, "{s}{c}{s}", .{ state, Io.Dir.path.sep, constants.daemon_dir_name });
    defer gpa.free(daemon_path);
    try Io.Dir.cwd().createDirPath(io, daemon_path);
    var dir = try Io.Dir.cwd().openDir(io, daemon_path, .{});
    defer dir.close(io);

    const start_s = Io.Clock.real.now(io).toSeconds();
    if (!daemonRuns(io, gpa, dir)) {
        try startDaemon(io);
        if (!try waitForDaemon(io, gpa, dir)) {
            try say(io, "no daemon, could not start one\n");
            return failed_exit_code;
        }
    }
    try dir.createDirPath(io, constants.in_dir_name);
    var in_dir = try dir.openDir(io, constants.in_dir_name, .{});
    defer in_dir.close(io);
    try inbox.writePairCode(io, in_dir, Io.Clock.real.now(io).toMilliseconds(), ownPid());
    return wait(io, gpa, dir, start_s);
}

fn wait(io: Io, gpa: std.mem.Allocator, dir: Io.Dir, start_s: i64) !u8 {
    const waited_from_ms = Io.Clock.awake.now(io).toMilliseconds();
    var shown: [constants.pair_code_digits]u8 = undefined;
    var shown_any = false;
    while (true) {
        const now_s = Io.Clock.real.now(io).toSeconds();
        const text = dir.readFileAlloc(io, constants.pairing_name, gpa, .limited(file_max_bytes)) catch |e| switch (e) {
            error.FileNotFound => null,
            else => return e,
        };
        defer if (text) |t| gpa.free(t);
        if (text) |t| {
            var parsed = std.json.parseFromSlice(Snapshot, gpa, t, .{ .ignore_unknown_fields = true }) catch null;
            defer if (parsed) |*p| p.deinit();
            const snapshot: Snapshot = if (parsed) |p| p.value else .{};
            switch (decide(snapshot, start_s, now_s, shown_any)) {
                .wait => {},
                .window => |w| if (!shown_any or !std.mem.eql(u8, &shown, w.code)) {
                    if (w.code.len != shown.len) return failed_exit_code;
                    @memcpy(&shown, w.code);
                    shown_any = true;
                    var buf: [128]u8 = undefined;
                    try say(io, try std.fmt.bufPrint(&buf, "Pairing code: {s} (valid for {d} s)\n", .{ w.code, w.seconds_left }));
                },
                .paired => |name| {
                    var buf: [constants.name_max_bytes + 32]u8 = undefined;
                    try say(io, try std.fmt.bufPrint(&buf, "Paired with {s}\n", .{name}));
                    return 0;
                },
                .failed => |reason| {
                    if (std.mem.eql(u8, reason, @tagName(pairing_file.Error.off))) {
                        try say(io, "Not paired: remote is off, turn it on with: tachytome remote on\n");
                        return failed_exit_code;
                    }
                    var buf: [128]u8 = undefined;
                    try say(io, try std.fmt.bufPrint(&buf, "Not paired: {s}\n", .{reason}));
                    return failed_exit_code;
                },
            }
        }
        if (!shown_any and Io.Clock.awake.now(io).toMilliseconds() - waited_from_ms > constants.pair_start_wait_ms) {
            try say(io, "Not paired: no pairing window\n");
            return failed_exit_code;
        }
        try io.sleep(.fromMilliseconds(constants.pair_poll_ms), .awake);
    }
}

/// Whether a daemon runs on the state in `dir`.
pub fn daemonRuns(io: Io, gpa: std.mem.Allocator, dir: Io.Dir) bool {
    const text = dir.readFileAlloc(io, constants.status_name, gpa, .limited(file_max_bytes)) catch return false;
    defer gpa.free(text);
    return status.isRunning(gpa, text, Io.Clock.real.now(io).toSeconds());
}

fn waitForDaemon(io: Io, gpa: std.mem.Allocator, dir: Io.Dir) !bool {
    const started_ms = Io.Clock.awake.now(io).toMilliseconds();
    while (Io.Clock.awake.now(io).toMilliseconds() - started_ms <= constants.pair_start_wait_ms) {
        if (daemonRuns(io, gpa, dir)) return true;
        try io.sleep(.fromMilliseconds(constants.pair_poll_ms), .awake);
    }
    return false;
}

/// Starts this executable with no arguments, detached: its own process group on POSIX so a closing
/// terminal's Ctrl+C does not reach it, no console window on Windows. Not waited for, it outlives us.
fn startDaemon(io: Io) !void {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try std.process.executablePath(io, &path_buf);
    _ = try std.process.spawn(io, .{
        .argv = &.{path_buf[0..len]},
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = if (builtin.os.tag == .windows) null else 0,
        .create_no_window = true,
    });
}

fn say(io: Io, text: []const u8) !void {
    try Io.File.stdout().writeStreamingAll(io, text);
}

/// This process's id.
pub fn ownPid() u32 {
    return switch (builtin.os.tag) {
        .linux => @intCast(std.os.linux.getpid()),
        .windows => std.os.windows.GetCurrentProcessId(),
        else => @intCast(std.c.getpid()),
    };
}

const test_start: i64 = 1000;

test "no file content yet waits, an open window shows its code and time left" {
    try std.testing.expectEqual(Step.wait, decide(.{}, test_start, test_start, false));
    const step = decide(.{ .code = "123456", .until = test_start + 120 }, test_start, test_start + 20, false);
    try std.testing.expectEqualStrings("123456", step.window.code);
    try std.testing.expectEqual(@as(i64, 100), step.window.seconds_left);
}

test "a fresh ok attempt is paired with the host's name" {
    const last: Snapshot.Last = .{ .at = test_start, .name = "desktop", .ok = true };
    const step = decide(.{ .last = last }, test_start, test_start + 5, true);
    try std.testing.expectEqualStrings("desktop", step.paired);
}

test "an attempt from before this run is ignored" {
    const last: Snapshot.Last = .{ .at = test_start - 1, .name = "old", .ok = true };
    try std.testing.expectEqual(Step.wait, decide(.{ .last = last }, test_start, test_start + 1, false));
}

test "a fresh failed attempt gives its error, also while the old code is still listed" {
    const last: Snapshot.Last = .{ .at = test_start + 3, .name = "x", .ok = false, .@"error" = "wrong_code" };
    const step = decide(.{ .last = last }, test_start, test_start + 4, true);
    try std.testing.expectEqualStrings("wrong_code", step.failed);
}

test "a window that closed without an attempt is expired" {
    const step = decide(.{}, test_start, test_start + 120, true);
    try std.testing.expectEqualStrings("expired", step.failed);
}

test "a window that is still listed long after its end is expired" {
    const open: Snapshot = .{ .code = "123456", .until = test_start + 120 };
    try std.testing.expect(decide(open, test_start, test_start + 121, true) == .window);
    try std.testing.expectEqualStrings("expired", decide(open, test_start, test_start + 123, true).failed);
}

test "the snapshot reads what the daemon writes" {
    const text = "{\"version\":1,\"code\":null,\"until\":null,\"last\":{\"at\":5,\"name\":\"d\",\"address\":\"a:1\",\"ok\":false,\"error\":\"busy\"}}\n";
    var parsed = try std.json.parseFromSlice(Snapshot, std.testing.allocator, text, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expectEqualStrings("busy", parsed.value.last.?.@"error".?);
    try std.testing.expect(parsed.value.code == null);
}
