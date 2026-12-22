//! `tachytome` in a terminal: attaches to the daemon, or to one it starts in the background, and shows its log
//! until the user detaches or stops it (see "Attaching" in doc/DESIGN.md).

const std = @import("std");
const builtin = @import("builtin");
const constants = @import("constants.zig");
const inbox = @import("inbox.zig");
const LogTail = @import("LogTail.zig");
const pair_command = @import("pair_command.zig");
const signals = @import("signals.zig");
const state_dir = @import("state_dir.zig");
const status = @import("status.zig");
const Terminal = @import("Terminal.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

const status_max_bytes = 4096;
const keys_text = "d detach, Ctrl+C stop\n";

/// What to do about something the user did.
const Action = enum { none, show_keys, detach, leave, ask_again, stop };

/// Remembers what Ctrl+C was already pressed for.
const Presses = struct {
    asked_ms: ?i64 = null,
    is_stopping: bool = false,

    /// `now_ms` is the awake clock, `is_rendering` only matters for Ctrl+C.
    fn next(presses: *Presses, event: Terminal.Event, now_ms: i64, is_rendering: bool) Action {
        switch (event) {
            .none => return .none,
            .other_key => return .show_keys,
            .detach => return .detach,
            .closed => return .leave,
            .interrupt => {},
        }
        // It takes too long, the daemon goes on stopping without us.
        if (presses.is_stopping) return .leave;
        const was_asked = if (presses.asked_ms) |at| now_ms - at <= constants.attach_again_ms else false;
        if (is_rendering and !was_asked) {
            presses.asked_ms = now_ms;
            return .ask_again;
        }
        presses.is_stopping = true;
        return .stop;
    }
};

/// Follows the daemon in `terminal`, returns the exit code. Null when none could be started: running one right
/// here says why.
pub fn run(init: std.process.Init, terminal: *const Terminal) !?u8 {
    const io = init.io;
    const gpa = init.gpa;
    const state = try state_dir.resolve(gpa, builtin.os.tag, init.environ_map);
    defer gpa.free(state);
    const daemon_path = try std.fmt.allocPrint(gpa, "{s}{c}{s}", .{ state, Io.Dir.path.sep, constants.daemon_dir_name });
    defer gpa.free(daemon_path);
    try Io.Dir.cwd().createDirPath(io, daemon_path);
    var dir = try Io.Dir.cwd().openDir(io, daemon_path, .{});
    defer dir.close(io);

    var tail = try LogTail.init(io, dir);
    if (pair_command.daemonRuns(io, gpa, dir)) {
        try tail.rewind(io, dir, constants.attach_lines);
        try say(io, "Attached, " ++ keys_text);
    } else {
        try pair_command.startDaemon(io);
        if (!try pair_command.waitForDaemon(io, gpa, dir)) return null;
        try say(io, "Started, " ++ keys_text);
    }
    try dir.createDirPath(io, constants.in_dir_name);
    var in_dir = try dir.openDir(io, constants.in_dir_name, .{});
    defer in_dir.close(io);
    try inbox.writeStay(io, in_dir, unixMs(io), pair_command.ownPid());
    signals.installAttached();
    return try follow(io, gpa, dir, in_dir, &tail, terminal);
}

fn follow(io: Io, gpa: Allocator, dir: Io.Dir, in_dir: Io.Dir, tail: *LogTail, terminal: *const Terminal) !u8 {
    var buf: [4096]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(io, &buf);
    var presses: Presses = .{};
    var daemon: status.Running = .{ .pid = 0, .is_rendering = false };
    var seen_ms = awakeMs(io);
    while (true) {
        try tail.poll(io, dir, &out.interface);
        try out.interface.flush();
        const event = try terminal.read(constants.tick_ms);
        const now_ms = awakeMs(io);
        switch (look(io, gpa, dir)) {
            .running => |running| {
                daemon = running;
                seen_ms = now_ms;
            },
            // Right after the machine slept the beat is old until the daemon writes the next one.
            .stale => if (now_ms - seen_ms > constants.attach_gone_ms) {
                try say(io, "The daemon is gone\n");
                return 1;
            },
            .stopped => {
                // Its last lines come after it took the file away.
                try io.sleep(.fromMilliseconds(constants.tick_ms), .awake);
                try tail.poll(io, dir, &out.interface);
                try out.interface.flush();
                return 0;
            },
        }
        switch (presses.next(event, now_ms, daemon.is_rendering)) {
            .none => {},
            .show_keys => try say(io, keys_text),
            .detach => {
                try say(io, "Detached, it keeps running\n");
                return 0;
            },
            .leave => return 0,
            .ask_again => try say(io, "It's rendering, press Ctrl+C again to stop it\n"),
            .stop => {
                try say(io, "Stopping\n");
                try inbox.writeStop(io, in_dir, unixMs(io), pair_command.ownPid(), daemon.pid);
            },
        }
    }
}

const Seen = union(enum) { running: status.Running, stale, stopped };

fn look(io: Io, gpa: Allocator, dir: Io.Dir) Seen {
    const text = dir.readFileAlloc(io, constants.status_name, gpa, .limited(status_max_bytes)) catch |e| switch (e) {
        error.FileNotFound => return .stopped,
        else => return .stale,
    };
    defer gpa.free(text);
    const running = status.running(gpa, text, Io.Clock.real.now(io).toSeconds()) orelse return .stale;
    return .{ .running = running };
}

fn awakeMs(io: Io) i64 {
    return Io.Clock.awake.now(io).toMilliseconds();
}

fn unixMs(io: Io) i64 {
    return Io.Clock.real.now(io).toMilliseconds();
}

fn say(io: Io, text: []const u8) !void {
    try Io.File.stdout().writeStreamingAll(io, text);
}

test "Ctrl+C stops an idle daemon right away, a second one leaves it stopping" {
    var presses: Presses = .{};
    try std.testing.expectEqual(.stop, presses.next(.interrupt, 0, false));
    try std.testing.expectEqual(.none, presses.next(.none, 1, false));
    try std.testing.expectEqual(.leave, presses.next(.interrupt, 2, true));
}

test "Ctrl+C while rendering asks first, again if the last one was long ago" {
    var presses: Presses = .{};
    try std.testing.expectEqual(.ask_again, presses.next(.interrupt, 0, true));
    try std.testing.expectEqual(.ask_again, presses.next(.interrupt, constants.attach_again_ms + 1, true));
    try std.testing.expectEqual(.stop, presses.next(.interrupt, constants.attach_again_ms + 2, true));
}

test "d detaches also while it stops, other keys show the keys" {
    var presses: Presses = .{ .is_stopping = true };
    try std.testing.expectEqual(.show_keys, presses.next(.other_key, 0, true));
    try std.testing.expectEqual(.detach, presses.next(.detach, 0, true));
}
