//! `tachytome` in a terminal: attaches to the daemon, or to one it starts in the background, and shows its log
//! until the user detaches or stops it (see "Attaching" in doc/DESIGN.md).

const std = @import("std");
const builtin = @import("builtin");
const Adding = @import("Adding.zig");
const AddPrompt = @import("AddPrompt.zig");
const Ask = @import("Ask.zig");
const constants = @import("constants.zig");
const inbox = @import("inbox.zig");
const LogTail = @import("LogTail.zig");
const pair_command = @import("pair_command.zig");
const pairing_file = @import("pairing_file.zig");
const pausing = @import("pausing.zig");
const Screen = @import("Screen.zig");
const signals = @import("signals.zig");
const state_dir = @import("state_dir.zig");
const status = @import("status.zig");
const switch_file = @import("switch_file.zig");
const Terminal = @import("Terminal.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

const status_max_bytes = 4096;
/// Room for the longest bottom line.
const bottom_max_bytes = 160;
/// What to do about something the user did.
const Action = union(enum) { none, detach, leave, stop, pause: pausing.Mode, pause_queue: bool, pair_code, answer: bool, add };

/// What `pairing.json` has for the user, whoever started it.
const Pairing = union(enum) {
    none,
    code: struct { digits: [constants.pair_code_digits]u8, seconds_left: i64 },
    /// A machine wants to pair.
    request: struct { id: Ask.Id, number: Ask.Number, is_answered: bool, seconds_left: i64 },
};

/// Remembers what the keys pressed so far were for.
const Presses = struct {
    asked_ms: ?i64 = null,
    stopping_ms: ?i64 = null,
    /// Asks what to do with the render of another machine.
    is_choosing: bool = false,
    /// Types the address and the code of a device into `prompt`.
    is_typing: bool = false,
    /// The device in `prompt` is being added.
    is_adding: bool = false,
    prompt: AddPrompt = .{},

    /// `now_ms` is the awake clock, `doing` what the daemon last said.
    fn next(presses: *Presses, event: Terminal.Event, now_ms: i64, doing: status.Doing, pairing: Pairing) Action {
        switch (event) {
            .none, .@"resume" => return .none,
            .closed => return .leave,
            .typed => |typed| return presses.nextTyped(&typed, doing, pairing),
            .interrupt => {},
        }
        presses.is_choosing = false;
        if (presses.is_typing) {
            presses.is_typing = false;
            return .none;
        }
        // It takes too long, the daemon goes on stopping without us.
        if (presses.stopping_ms != null) return .leave;
        if (doing.is_rendering and !presses.isAsking(now_ms)) {
            presses.asked_ms = now_ms;
            return .none;
        }
        presses.stopping_ms = now_ms;
        return .stop;
    }

    fn nextTyped(presses: *Presses, typed: *const Terminal.Typed, doing: status.Doing, pairing: Pairing) Action {
        if (presses.is_typing) {
            const outcome = presses.prompt.take(typed.text());
            if (outcome == .typing) return .none;
            presses.is_typing = false;
            if (outcome == .cancelled) return .none;
            presses.is_adding = true;
            return .add;
        }
        const key = typed.key() orelse return .none;
        if (key == 'd') return .detach;
        if (presses.stopping_ms != null) return .none;
        if (presses.is_choosing) {
            const action: Action = switch (key) {
                'c' => .{ .pause = .on },
                'w' => .{ .pause = .when_done },
                std.ascii.control_code.esc => .none,
                else => return .none,
            };
            presses.is_choosing = false;
            return action;
        }
        switch (key) {
            'p' => {
                if (doing.pause != .off) return .{ .pause = .off };
                if (!doing.has_guest) return .{ .pause = .on };
                // The render of this machine just freezes, the one of another has to go back or finish.
                presses.is_choosing = true;
            },
            'P' => return .{ .pause_queue = !doing.is_queue_paused },
            'c' => return .pair_code,
            'y', 'n' => if (pairing == .request) return .{ .answer = key == 'y' },
            'a' => if (!presses.is_adding) {
                presses.prompt = .{};
                presses.is_typing = true;
            },
            else => {},
        }
        return .none;
    }

    /// What the bottom line says, in `buffer` or a constant.
    fn text(presses: *const Presses, buffer: *[bottom_max_bytes]u8, now_ms: i64, doing: status.Doing, pairing: Pairing) []const u8 {
        if (presses.stopping_ms != null) return "Stopping";
        if (presses.isAsking(now_ms)) return "Rendering, Ctrl+C again to stop it";
        if (presses.is_choosing) return "Rendering for another machine, c cancel it, w wait for it, Esc back";
        if (presses.is_typing) return presses.prompt.text(buffer[0..AddPrompt.text_max_bytes]);
        const printed = switch (pairing) {
            .request => |request| if (request.is_answered)
                std.fmt.bufPrint(buffer, "Accepted, waiting for its yes, n refuse ({d} s left)", .{request.seconds_left})
            else
                std.fmt.bufPrint(buffer, "Does it show {s} too? y accept, n refuse ({d} s left)", .{ request.number, request.seconds_left }),
            .code => |code| std.fmt.bufPrint(buffer, pair_command.code_format ++ leave_keys, .{ code.digits, code.seconds_left }),
            .none => if (presses.is_adding) "Adding it" ++ leave_keys else keysText(doing),
        };
        return printed catch unreachable; // `bottom_max_bytes` has room for all of them.
    }

    const leave_keys = ", d detach, Ctrl+C stop";

    /// All of them fit in 80 columns.
    fn keysText(doing: status.Doing) []const u8 {
        const rest = ", c pair, a add" ++ leave_keys;
        if (doing.is_queue_paused) return switch (doing.pause) {
            .off => "Queue paused, p pause, P resume queue" ++ rest,
            .when_done => "Queue paused, this when done, p/P resume" ++ rest,
            .on => "Paused, queue too, p/P resume" ++ rest,
        };
        return switch (doing.pause) {
            .off => "p pause, P pause queue" ++ rest,
            .when_done => "Pauses when done, p resume, P pause queue" ++ rest,
            .on => "Paused, p resume, P pause queue" ++ rest,
        };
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
    var state_folder = try Io.Dir.cwd().openDir(io, state, .{});
    defer state_folder.close(io);
    var dir = try state_folder.openDir(io, constants.daemon_dir_name, .{});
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
    return try follow(gpa, .{ .io = io, .state = state_folder, .daemon = dir, .in = in_dir }, &tail, terminal);
}

fn follow(gpa: Allocator, place: Adding.Place, tail: *LogTail, terminal: *const Terminal) !u8 {
    const io = place.io;
    const dir = place.daemon;
    const in_dir = place.in;
    // Emptied every round.
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buf: [4096]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(io, &buf);
    var screen: Screen = .{ .writer = &out.interface };
    var lines: Io.Writer.Allocating = .init(gpa);
    defer lines.deinit();
    var bottom: [bottom_max_bytes]u8 = undefined;
    var presses: Presses = .{};
    var adding: ?Adding = null;
    var pairing: Pairing = .none;
    var daemon: status.Running = .{ .pid = 0 };
    var seen_ms = awakeMs(io);
    while (true) {
        _ = arena_state.reset(.retain_capacity);
        lines.clearRetainingCapacity();
        try tail.poll(io, dir, &lines.writer);
        pairing = try lookAtPairing(place, arena, pairing, &lines.writer);
        if (adding) |*running| if (try running.poll(arena)) |result| {
            try lines.writer.writeAll(try result.text(arena));
            adding = null;
            presses.is_adding = false;
        };
        try screen.show(lines.written(), presses.text(&bottom, awakeMs(io), daemon.doing, pairing));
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
        switch (presses.next(event, now_ms, daemon.doing, pairing)) {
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
            .pair_code => if (switch_file.read(io, dir, constants.remote_name))
                try inbox.writePairCode(io, in_dir, unixMs(io), pair_command.ownPid())
            else
                try screen.show(try std.fmt.allocPrint(arena, "No code, {s}\n", .{pairing_file.describe("off")}), ""),
            .answer => |yes| if (pairing == .request) try inbox.writeAskAnswer(io, in_dir, unixMs(io), pair_command.ownPid(), &pairing.request.id, yes),
            .add => adding = Adding.start(place, arena, presses.prompt.address(), presses.prompt.code(), null) catch |e| failed: {
                presses.is_adding = false;
                try screen.show(try std.fmt.allocPrint(arena, "Not added: {t}\n", .{e}), "");
                break :failed null;
            },
        }
    }
}

/// Shows `text` as the last line. Windows closes the window with the program, so there it stays until Ctrl+C.
fn end(screen: *Screen, terminal: *const Terminal, text: []const u8) !void {
    if (builtin.os.tag != .windows) return screen.show(text, "");
    try screen.show(text, "Ctrl+C close");
    while (try terminal.read(constants.tick_ms) == .none) {}
}

/// Writes a line about a request that wasn't there `before`.
fn lookAtPairing(place: Adding.Place, arena: Allocator, before: Pairing, lines: *Io.Writer) !Pairing {
    const snapshot = place.readFile(pair_command.Snapshot, arena, constants.pairing_name) orelse return .none;
    const now = pairingOf(snapshot, Io.Clock.real.now(place.io).toSeconds());
    if (now != .request) return now;
    if (before != .request or !std.mem.eql(u8, &before.request.id, &now.request.id)) {
        try lines.print("{s} wants to pair, number: {s}\n", .{ snapshot.request.?.name, snapshot.request.?.number });
    }
    return now;
}

/// A daemon that was killed leaves its file, so what ended long ago is nothing.
fn pairingOf(snapshot: pair_command.Snapshot, now_s: i64) Pairing {
    if (snapshot.request) |request| if (request.incoming and request.id.len == @sizeOf(Ask.Id) and request.number.len == @sizeOf(Ask.Number) and now_s <= request.until + pair_command.until_slack_s) {
        return .{ .request = .{ .id = request.id[0..@sizeOf(Ask.Id)].*, .number = request.number[0..@sizeOf(Ask.Number)].*, .is_answered = request.answered, .seconds_left = @max(request.until - now_s, 0) } };
    };
    const code = snapshot.code orelse return .none;
    const until = snapshot.until orelse return .none;
    if (code.len != constants.pair_code_digits or now_s > until + pair_command.until_slack_s) return .none;
    return .{ .code = .{ .digits = code[0..constants.pair_code_digits].*, .seconds_left = @max(until - now_s, 0) } };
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

fn press(char: u8) Terminal.Event {
    return .{ .typed = .of(&.{char}) };
}

fn expectText(expected: []const u8, presses: *const Presses, now_ms: i64, doing: status.Doing, pairing: Pairing) !void {
    var buffer: [bottom_max_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(expected, presses.text(&buffer, now_ms, doing, pairing));
}

const keys_text = "p pause, P pause queue, c pair, a add, d detach, Ctrl+C stop";

test "Ctrl+C stops an idle daemon right away, a second one leaves it stopping" {
    var presses: Presses = .{};
    try std.testing.expectEqual(.stop, presses.next(.interrupt, 0, .{}, .none));
    try std.testing.expectEqual(.none, presses.next(.none, 1, .{}, .none));
    try std.testing.expectEqual(.leave, presses.next(.interrupt, 2, .{ .is_rendering = true }, .none));
}

test "Ctrl+C while rendering asks first, again if the last one was long ago" {
    const later = constants.attach_again_ms + 1;
    var presses: Presses = .{};
    try std.testing.expectEqual(.none, presses.next(.interrupt, 0, .{ .is_rendering = true }, .none));
    try expectText("Rendering, Ctrl+C again to stop it", &presses, 1, .{}, .none);
    try expectText(keys_text, &presses, later, .{}, .none);
    try std.testing.expectEqual(.none, presses.next(.interrupt, later, .{ .is_rendering = true }, .none));
    try std.testing.expectEqual(.stop, presses.next(.interrupt, later + 1, .{ .is_rendering = true }, .none));
    try expectText("Stopping", &presses, later + 1, .{}, .none);
}

test "a daemon that doesn't stop is given up on, one that nobody stopped never is" {
    var presses: Presses = .{};
    try std.testing.expect(!presses.isStuck(constants.attach_stop_ms * 2));
    try std.testing.expectEqual(.stop, presses.next(.interrupt, 5, .{}, .none));
    try std.testing.expect(!presses.isStuck(5 + constants.attach_stop_ms));
    try std.testing.expect(presses.isStuck(6 + constants.attach_stop_ms));
}

test "d detaches also while it stops, other keys do nothing then" {
    var presses: Presses = .{ .stopping_ms = 0 };
    for ("pPcay") |key| try std.testing.expectEqual(.none, presses.next(press(key), 0, .{}, .none));
    try std.testing.expectEqual(.detach, presses.next(press('d'), 0, .{ .is_rendering = true }, .none));
}

test "p pauses and resumes, a render for another machine asks first" {
    const guest: status.Doing = .{ .is_rendering = true, .has_guest = true };
    var presses: Presses = .{};
    try std.testing.expectEqual(Action{ .pause = .on }, presses.next(press('p'), 0, .{}, .none));
    try std.testing.expectEqual(Action{ .pause = .on }, presses.next(press('p'), 0, .{ .is_rendering = true }, .none));
    try std.testing.expectEqual(Action{ .pause = .off }, presses.next(press('p'), 0, .{ .pause = .on }, .none));
    try std.testing.expectEqual(Action{ .pause = .off }, presses.next(press('p'), 0, .{ .is_rendering = true, .has_guest = true, .pause = .when_done }, .none));
    try std.testing.expectEqual(.none, presses.next(press('w'), 0, guest, .none));

    for ([_]u8{ 'c', 'w', std.ascii.control_code.esc }, [_]Action{ .{ .pause = .on }, .{ .pause = .when_done }, .none }) |key, action| {
        try std.testing.expectEqual(.none, presses.next(press('p'), 0, guest, .none));
        try expectText("Rendering for another machine, c cancel it, w wait for it, Esc back", &presses, 0, .{}, .none);
        try std.testing.expectEqual(.none, presses.next(press('P'), 0, guest, .none));
        try std.testing.expectEqual(action, presses.next(press(key), 0, guest, .none));
        try expectText(keys_text, &presses, 0, .{}, .none);
    }
}

test "P pauses and resumes the queue whatever the machine does" {
    var presses: Presses = .{};
    try std.testing.expectEqual(Action{ .pause_queue = true }, presses.next(press('P'), 0, .{ .is_rendering = true }, .none));
    try std.testing.expectEqual(Action{ .pause_queue = false }, presses.next(press('P'), 0, .{ .pause = .on, .is_queue_paused = true }, .none));
}

test "the keys fit in 80 columns whatever is paused" {
    for (std.enums.values(pausing.Mode)) |mode| {
        for ([_]bool{ false, true }) |queue| try std.testing.expect(Presses.keysText(.{ .pause = mode, .is_queue_paused = queue }).len < 80);
    }
}

test "c asks for a code, which stays on the bottom line with the time it has left" {
    var presses: Presses = .{};
    try std.testing.expectEqual(.pair_code, presses.next(press('c'), 0, .{}, .none));
    var snapshot: pair_command.Snapshot = .{ .code = "123456", .until = 1120 };
    try expectText("Pairing code: 123456 (valid for 118 s), d detach, Ctrl+C stop", &presses, 0, .{}, pairingOf(snapshot, 1002));
    try std.testing.expectEqual(.none, pairingOf(snapshot, 1123));
    snapshot = .{};
    try std.testing.expectEqual(.none, pairingOf(snapshot, 1002));
}

test "y and n answer a machine that wants to pair, and only then" {
    var presses: Presses = .{};
    const id: Ask.Id = @splat('a');
    var snapshot: pair_command.Snapshot = .{ .code = "654321", .until = 1120, .request = .{ .id = &id, .name = "desk", .number = "123456", .until = 1100, .incoming = true, .answered = false } };
    const asked = pairingOf(snapshot, 1000);
    try expectText("Does it show 123456 too? y accept, n refuse (100 s left)", &presses, 0, .{}, asked);
    try std.testing.expectEqual(Action{ .answer = true }, presses.next(press('y'), 0, .{}, asked));
    snapshot.request.?.answered = true;
    try expectText("Accepted, waiting for its yes, n refuse (90 s left)", &presses, 0, .{}, pairingOf(snapshot, 1010));
    try std.testing.expectEqual(Action{ .answer = false }, presses.next(press('n'), 0, .{}, asked));
    try std.testing.expectEqual(.none, presses.next(press('y'), 0, .{}, .none));
    // One this machine sent is the other one's to answer.
    snapshot.request.?.incoming = false;
    try std.testing.expect(pairingOf(snapshot, 1000) == .code);
}

test "a types an address and a code, keys are text then and Ctrl+C only cancels" {
    var presses: Presses = .{};
    try std.testing.expectEqual(.none, presses.next(press('a'), 0, .{}, .none));
    for ("dpc") |key| try std.testing.expectEqual(.none, presses.next(press(key), 0, .{}, .none));
    try expectText("Address of the device, Esc cancel: dpc", &presses, 0, .{}, .none);
    try std.testing.expectEqual(.none, presses.next(.interrupt, 0, .{}, .none));
    try expectText(keys_text, &presses, 0, .{}, .none);

    _ = presses.next(press('a'), 0, .{}, .none);
    _ = presses.next(.{ .typed = .of("desk\n") }, 0, .{}, .none);
    try std.testing.expectEqual(.add, presses.next(.{ .typed = .of("123456\n") }, 0, .{}, .none));
    try std.testing.expectEqualStrings("desk", presses.prompt.address());
    try expectText("Adding it, d detach, Ctrl+C stop", &presses, 0, .{}, .none);
    // Not another one before that is done, its address is still needed.
    _ = presses.next(press('a'), 0, .{}, .none);
    try std.testing.expectEqualStrings("desk", presses.prompt.address());
}
