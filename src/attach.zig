//! `tachytome` in a terminal: attaches to the daemon, or to one it starts in the background, and shows its log
//! until the user detaches or stops it (see "Attaching" in doc/DESIGN.md).

const std = @import("std");
const builtin = @import("builtin");
const constants = @import("constants.zig");
const inbox = @import("inbox.zig");
const LogTail = @import("LogTail.zig");
const pair_command = @import("pair_command.zig");
const pausing = @import("pausing.zig");
const signals = @import("signals.zig");
const state_dir = @import("state_dir.zig");
const status = @import("status.zig");
const Terminal = @import("Terminal.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

const status_max_bytes = 4096;
/// What to do about something the user did.
const Action = union(enum) { none, detach, leave, stop, pause: pausing.Mode, pause_queue: bool };

/// Remembers what the keys pressed so far were for.
const Presses = struct {
    asked_ms: ?i64 = null,
    stopping_ms: ?i64 = null,
    /// Asks what to do with the render of another machine.
    is_choosing: bool = false,

    /// `now_ms` is the awake clock, `doing` what the daemon last said.
    fn next(presses: *Presses, event: Terminal.Event, now_ms: i64, doing: status.Doing) Action {
        switch (event) {
            .none, .@"resume" => return .none,
            .detach => return .detach,
            .closed => return .leave,
            .pause, .cancel, .wait, .escape => return presses.nextPause(event, doing),
            .pause_queue => return if (presses.stopping_ms == null and !presses.is_choosing) .{ .pause_queue = !doing.is_queue_paused } else .none,
            .interrupt => {},
        }
        presses.is_choosing = false;
        // It takes too long, the daemon goes on stopping without us.
        if (presses.stopping_ms != null) return .leave;
        if (doing.is_rendering and !presses.isAsking(now_ms)) {
            presses.asked_ms = now_ms;
            return .none;
        }
        presses.stopping_ms = now_ms;
        return .stop;
    }

    /// The render of this machine just freezes, the one of another has to go back or finish, so that asks first.
    fn nextPause(presses: *Presses, event: Terminal.Event, doing: status.Doing) Action {
        if (presses.stopping_ms != null) return .none;
        if (presses.is_choosing) {
            const action: Action = switch (event) {
                .cancel => .{ .pause = .on },
                .wait => .{ .pause = .when_done },
                .escape => .none,
                else => return .none,
            };
            presses.is_choosing = false;
            return action;
        }
        if (event != .pause) return .none;
        if (doing.pause != .off) return .{ .pause = .off };
        if (!doing.has_guest) return .{ .pause = .on };
        presses.is_choosing = true;
        return .none;
    }

    /// What the bottom line says.
    fn text(presses: *const Presses, now_ms: i64, doing: status.Doing) []const u8 {
        if (presses.stopping_ms != null) return "Stopping";
        if (presses.isAsking(now_ms)) return "Rendering, Ctrl+C again to stop it";
        if (presses.is_choosing) return "Rendering for another machine, c cancel it, w wait for it, Esc back";
        return switch (doing.is_queue_paused) {
            inline else => |is_queue_paused| switch (doing.pause) {
                .off => (if (is_queue_paused) "Queue paused, p pause" else "p pause") ++ comptime rest(is_queue_paused),
                .when_done => (if (is_queue_paused) "Pausing when done, queue paused, p resume" else "Pausing when done, p resume") ++ comptime rest(is_queue_paused),
                .on => (if (is_queue_paused) "Paused, queue too, p resume" else "Paused, p resume") ++ comptime rest(is_queue_paused),
            },
        };
    }

    fn rest(comptime is_queue_paused: bool) []const u8 {
        return (if (is_queue_paused) ", P resume queue" else ", P pause queue") ++ ", d detach, Ctrl+C stop";
    }

    /// Whether it was asked to stop so long ago that it won't.
    fn isStuck(presses: *const Presses, now_ms: i64) bool {
        const at = presses.stopping_ms orelse return false;
        return now_ms - at > constants.attach_stop_ms;
    }

    fn isAsking(presses: *const Presses, now_ms: i64) bool {
        const at = presses.asked_ms orelse return false;
        return now_ms - at <= constants.attach_again_ms;
    }
};

/// The log with one line kept below it. Overwrites that line with spaces, which needs no escape sequences.
const Screen = struct {
    writer: *Io.Writer,
    bottom: []const u8 = "",

    /// Adds `lines`, whole ones, and shows `bottom` under them. Does nothing when nothing changed.
    fn show(screen: *Screen, lines: []const u8, bottom: []const u8) !void {
        if (lines.len == 0 and std.mem.eql(u8, screen.bottom, bottom)) return;
        if (screen.bottom.len > 0) {
            try screen.writer.writeByte('\r');
            try screen.writer.splatByteAll(' ', screen.bottom.len);
            try screen.writer.writeByte('\r');
        }
        try screen.writer.writeAll(lines);
        try screen.writer.writeAll(bottom);
        try screen.writer.flush();
        screen.bottom = bottom;
    }

    /// Shows the bottom line again after something else wrote to the terminal.
    fn redraw(screen: *Screen) !void {
        const bottom = screen.bottom;
        screen.bottom = "";
        try screen.show("", bottom);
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
    } else {
        try pair_command.startDaemon(io);
        if (!try pair_command.waitForDaemon(io, gpa, dir)) return null;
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
    var screen: Screen = .{ .writer = &out.interface };
    var lines: Io.Writer.Allocating = .init(gpa);
    defer lines.deinit();
    var presses: Presses = .{};
    var daemon: status.Running = .{ .pid = 0 };
    var seen_ms = awakeMs(io);
    while (true) {
        lines.clearRetainingCapacity();
        try tail.poll(io, dir, &lines.writer);
        try screen.show(lines.written(), presses.text(awakeMs(io), daemon.doing));
        const event = try terminal.read(constants.tick_ms);
        if (event == .@"resume") try screen.redraw();
        const now_ms = awakeMs(io);
        switch (look(io, gpa, dir)) {
            .running => |running| {
                daemon = running;
                seen_ms = now_ms;
            },
            // Right after the machine slept the beat is old until the daemon writes the next one.
            .stale => if (now_ms - seen_ms > constants.attach_gone_ms) {
                try end(&screen, terminal, "The daemon is gone\n");
                return 1;
            },
            .stopped => {
                // Its last lines come after it took the file away.
                try io.sleep(.fromMilliseconds(constants.tick_ms), .awake);
                lines.clearRetainingCapacity();
                try tail.poll(io, dir, &lines.writer);
                try screen.show(lines.written(), "");
                return 0;
            },
        }
        if (presses.isStuck(now_ms)) {
            var text_buf: [128]u8 = undefined;
            const command = if (builtin.os.tag == .windows) "taskkill /F /PID" else "kill";
            try end(&screen, terminal, try std.fmt.bufPrint(&text_buf, "It didn't stop, this does it: {s} {d}\n", .{ command, daemon.pid }));
            return 1;
        }
        switch (presses.next(event, now_ms, daemon.doing)) {
            .none => {},
            .detach => {
                try screen.show("Detached, it keeps running\n", "");
                return 0;
            },
            .leave => {
                try screen.show("", "");
                return 0;
            },
            .stop => try inbox.writeStop(io, in_dir, unixMs(io), pair_command.ownPid(), daemon.pid),
            .pause => |mode| try inbox.writePause(io, in_dir, unixMs(io), pair_command.ownPid(), mode),
            .pause_queue => |paused| try inbox.write(io, gpa, in_dir, unixMs(io), pair_command.ownPid(), .{ .type = if (paused) "queue_pause" else "queue_resume" }),
        }
    }
}

/// Shows `text` as the last line. Windows closes the window with the program, so there it stays until Ctrl+C.
fn end(screen: *Screen, terminal: *const Terminal, text: []const u8) !void {
    if (builtin.os.tag != .windows) return screen.show(text, "");
    try screen.show(text, "Ctrl+C close");
    while (try terminal.read(constants.tick_ms) == .none) {}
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

test "Ctrl+C stops an idle daemon right away, a second one leaves it stopping" {
    var presses: Presses = .{};
    try std.testing.expectEqual(.stop, presses.next(.interrupt, 0, .{}));
    try std.testing.expectEqual(.none, presses.next(.none, 1, .{}));
    try std.testing.expectEqual(.leave, presses.next(.interrupt, 2, .{ .is_rendering = true }));
}

test "Ctrl+C while rendering asks first, again if the last one was long ago" {
    const later = constants.attach_again_ms + 1;
    var presses: Presses = .{};
    try std.testing.expectEqual(.none, presses.next(.interrupt, 0, .{ .is_rendering = true }));
    try std.testing.expectEqualStrings("Rendering, Ctrl+C again to stop it", presses.text(1, .{}));
    try std.testing.expectEqualStrings("p pause, P pause queue, d detach, Ctrl+C stop", presses.text(later, .{}));
    try std.testing.expectEqual(.none, presses.next(.interrupt, later, .{ .is_rendering = true }));
    try std.testing.expectEqual(.stop, presses.next(.interrupt, later + 1, .{ .is_rendering = true }));
    try std.testing.expectEqualStrings("Stopping", presses.text(later + 1, .{}));
}

test "a daemon that doesn't stop is given up on, one that nobody stopped never is" {
    var presses: Presses = .{};
    try std.testing.expect(!presses.isStuck(constants.attach_stop_ms * 2));
    try std.testing.expectEqual(.stop, presses.next(.interrupt, 5, .{}));
    try std.testing.expect(!presses.isStuck(5 + constants.attach_stop_ms));
    try std.testing.expect(presses.isStuck(6 + constants.attach_stop_ms));
}

test "d detaches also while it stops" {
    var presses: Presses = .{ .stopping_ms = 0 };
    try std.testing.expectEqual(.detach, presses.next(.detach, 0, .{ .is_rendering = true }));
}

test "p pauses and resumes, a render for another machine asks first" {
    const guest: status.Doing = .{ .is_rendering = true, .has_guest = true };
    var presses: Presses = .{};
    try std.testing.expectEqual(Action{ .pause = .on }, presses.next(.pause, 0, .{}));
    try std.testing.expectEqual(Action{ .pause = .on }, presses.next(.pause, 0, .{ .is_rendering = true }));
    try std.testing.expectEqual(Action{ .pause = .off }, presses.next(.pause, 0, .{ .pause = .on }));
    try std.testing.expectEqual(Action{ .pause = .off }, presses.next(.pause, 0, .{ .is_rendering = true, .has_guest = true, .pause = .when_done }));
    try std.testing.expectEqual(.none, presses.next(.wait, 0, guest));

    for ([_]Terminal.Event{ .cancel, .wait, .escape }, [_]Action{ .{ .pause = .on }, .{ .pause = .when_done }, .none }) |key, action| {
        try std.testing.expectEqual(.none, presses.next(.pause, 0, guest));
        try std.testing.expect(std.mem.startsWith(u8, presses.text(0, .{}), "Rendering for another machine"));
        try std.testing.expectEqual(action, presses.next(key, 0, guest));
        try std.testing.expectEqualStrings("p pause, P pause queue, d detach, Ctrl+C stop", presses.text(0, .{}));
    }
}

test "P pauses and resumes the queue whatever the machine does, but not in the middle of a question" {
    var presses: Presses = .{};
    try std.testing.expectEqual(Action{ .pause_queue = true }, presses.next(.pause_queue, 0, .{ .is_rendering = true }));
    try std.testing.expectEqual(Action{ .pause_queue = false }, presses.next(.pause_queue, 0, .{ .pause = .on, .is_queue_paused = true }));
    try std.testing.expectEqualStrings("Queue paused, p pause, P resume queue, d detach, Ctrl+C stop", presses.text(0, .{ .is_queue_paused = true }));
    try std.testing.expectEqualStrings("Paused, queue too, p resume, P resume queue, d detach, Ctrl+C stop", presses.text(0, .{ .pause = .on, .is_queue_paused = true }));
    presses.is_choosing = true;
    try std.testing.expectEqual(.none, presses.next(.pause_queue, 0, .{}));
}

test "the bottom line stays under the log and is only written when something changed" {
    var written: Io.Writer.Allocating = .init(std.testing.allocator);
    defer written.deinit();
    var screen: Screen = .{ .writer = &written.writer };
    try screen.show("a\n", "keys");
    try screen.show("", "keys");
    try screen.show("b\n", "keys");
    try screen.show("", "");
    try std.testing.expectEqualStrings("a\nkeys\r    \rb\nkeys\r    \r", written.written());
}
