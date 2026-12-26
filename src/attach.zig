//! `tachytome` in a terminal: attaches to the daemon, or to one it starts in the background, and shows the panel
//! until the user leaves or stops it (see "Attaching" in doc/DESIGN.md).

const std = @import("std");
const builtin = @import("builtin");
const Adding = @import("Adding.zig");
const Ask = @import("Ask.zig");
const Canvas = @import("Canvas.zig");
const constants = @import("constants.zig");
const firewall = @import("firewall.zig");
const inbox = @import("inbox.zig");
const LogTail = @import("LogTail.zig");
const options = @import("options.zig");
const Overview = @import("Overview.zig");
const own_name = @import("own_name.zig");
const pair_command = @import("pair_command.zig");
const pairing_file = @import("pairing_file.zig");
const Panel = @import("Panel.zig");
const panel_view = @import("panel_view.zig");
const signals = @import("signals.zig");
const state_dir = @import("state_dir.zig");
const status = @import("status.zig");
const switch_file = @import("switch_file.zig");
const Terminal = @import("Terminal.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

const status_max_bytes = 4096;
/// Lines of the log that stay in the terminal after the daemon stopped, they may say why.
const last_lines = 10;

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
    var name_buffer: [constants.name_max_bytes]u8 = undefined;
    return try follow(gpa, .{ .io = io, .state = state_folder, .daemon = dir, .in = in_dir }, &tail, terminal, own_name.read(&name_buffer, init.environ_map));
}

/// How it ended, `code` is the exit code.
const End = union(enum) {
    detached,
    /// The terminal is gone, or the user doesn't want to wait.
    left,
    stopped,
    gone,
    stuck: u32,

    fn code(end: End) u8 {
        return switch (end) {
            .detached, .left, .stopped => 0,
            .gone, .stuck => 1,
        };
    }
};

fn follow(gpa: Allocator, place: Adding.Place, tail: *LogTail, terminal: *const Terminal, name: []const u8) !u8 {
    const io = place.io;
    var buf: [4096]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(io, &buf);
    const writer = &out.interface;
    var log: Io.Writer.Allocating = .init(gpa);
    defer log.deinit();
    const end = shown: {
        var canvas: Canvas = try .open(gpa, writer);
        defer canvas.close();
        break :shown try show(gpa, place, tail, terminal, name, &canvas, &log);
    };
    switch (end) {
        .detached => try writer.writeAll("Detached, it keeps running\n"),
        .left => {},
        .stopped => try writer.writeAll(lastLines(log.written(), last_lines)),
        .gone => try writer.print("{s}The daemon is gone\n", .{lastLines(log.written(), last_lines)}),
        .stuck => |pid| try writer.print("It didn't stop, this does it: {s} {d}\n", .{ if (builtin.os.tag == .windows) "taskkill /F /PID" else "kill", pid }),
    }
    try writer.flush();
    // Windows closes the window with the program.
    if (builtin.os.tag == .windows and end.code() != 0) {
        try writer.writeAll("Ctrl+C close");
        try writer.flush();
        while (try terminal.read(constants.tick_ms) == .none) {}
    }
    return end.code();
}

fn show(gpa: Allocator, place: Adding.Place, tail: *LogTail, terminal: *const Terminal, name: []const u8, canvas: *Canvas, log: *Io.Writer.Allocating) !End {
    const io = place.io;
    // Emptied every round.
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Emptied when the files are read again.
    var overview_arena: std.heap.ArenaAllocator = .init(gpa);
    defer overview_arena.deinit();
    var overview: Overview = .{};
    var read_ms: ?i64 = null;
    var acted_ms: ?i64 = null;
    var panel: Panel = .{};
    var adding: ?Adding = null;
    var daemon: status.Running = .{ .pid = 0 };
    var seen_ms = awakeMs(io);
    // Without a client the daemon reads the list only when it's told to.
    try place.send(gpa, .{ .type = "list" });
    while (true) {
        _ = arena_state.reset(.retain_capacity);
        try tail.poll(io, place.daemon, &log.writer);
        dropOldLines(log);
        if (adding) |*running| if (try running.poll(arena)) |result| {
            panel.say(std.mem.trimEnd(u8, try result.text(arena), "\n"));
            adding = null;
            panel.is_adding = false;
        };
        const now_ms = awakeMs(io);
        const is_eager = if (acted_ms) |ms| now_ms - ms < constants.panel_eager_ms else false;
        if (read_ms == null or is_eager or now_ms - read_ms.? >= constants.panel_refresh_ms) {
            _ = overview_arena.reset(.retain_capacity);
            overview = try .read(overview_arena.allocator(), place);
            panel.settle(overview.rows);
            read_ms = now_ms;
        }
        const now: Panel.Now = .{ .ms = now_ms, .doing = daemon.doing, .pairing = readPairing(place, arena) };
        const size = Terminal.size(io);
        try canvas.show(size, try panel_view.draw(arena, size, &panel, .{
            .name = name,
            .version = daemon.release(),
            .now = now,
            .overview = overview,
            .log = log.written(),
        }));
        const event = try terminal.read(constants.tick_ms);
        if (event == .@"resume") try canvas.redraw();
        switch (look(io, gpa, place.daemon)) {
            .running => |running| {
                daemon = running;
                seen_ms = awakeMs(io);
            },
            // Right after the machine slept the beat is old until the daemon writes the next one.
            .stale => if (awakeMs(io) - seen_ms > constants.attach_gone_ms) return .gone,
            .stopped => {
                // Its last lines come after it took the file away.
                try io.sleep(.fromMilliseconds(constants.tick_ms), .awake);
                try tail.poll(io, place.daemon, &log.writer);
                return .stopped;
            },
        }
        if (panel.isStuck(awakeMs(io))) return .{ .stuck = daemon.pid };
        const action = panel.next(event, .{ .ms = awakeMs(io), .doing = daemon.doing, .pairing = now.pairing }, overview.rows);
        switch (action) {
            .none => continue,
            .detach => return .detached,
            .leave => return .left,
            .stop => try inbox.writeStop(io, place.in, unixMs(io), pair_command.ownPid(), daemon.pid),
            .add => adding = Adding.start(place, arena, panel.prompt.address(), panel.prompt.code(), null) catch |e| failed: {
                panel.is_adding = false;
                panel.say(try std.fmt.allocPrint(arena, "Not added: {t}", .{e}));
                break :failed null;
            },
            // A list or an option that can't be written is no reason to leave.
            else => if (act(gpa, arena, place, action, now.pairing)) |news| {
                if (news.len > 0) panel.say(news);
            } else |e| panel.say(try std.fmt.allocPrint(arena, "That didn't work: {t}", .{e})),
        }
        acted_ms = awakeMs(io);
    }
}

/// Does what doesn't need the panel, returns what to say about it or nothing.
fn act(gpa: Allocator, arena: Allocator, place: Adding.Place, action: Panel.Action, pairing: Panel.Pairing) ![]const u8 {
    const io = place.io;
    const pid = pair_command.ownPid();
    switch (action) {
        .none, .detach, .leave, .stop, .add => unreachable, // `show` does them
        .pause => |mode| try inbox.writePause(io, place.in, unixMs(io), pid, mode),
        .pause_queue => |paused| try place.send(arena, .{ .type = if (paused) "queue_pause" else "queue_resume" }),
        .pair_code => {
            if (!switch_file.read(io, place.daemon, constants.remote_name)) return "No code, remote is off, turn it on under Settings";
            try inbox.writePairCode(io, place.in, unixMs(io), pid);
        },
        .answer => |yes| if (pairing == .request) try inbox.writeAskAnswer(io, place.in, unixMs(io), pid, &pairing.request.id, yes),
        .turn => |wish| if (!try place.turn(arena, wish.name, wish.on)) return "It isn't in the list any more",
        .remove => |name| return if (try place.remove(arena, name)) try std.fmt.allocPrint(arena, "Removed {s}", .{name}) else "It isn't in the list any more",
        .pause_render => |wish| try place.send(arena, .{ .type = if (wish.paused) "pause" else "resume", .id = wish.id }),
        .retry => |id| try place.send(arena, .{ .type = "retry", .id = id }),
        .cancel => |id| try place.send(arena, .{ .type = "cancel", .id = id }),
        .change => |setting| return change(gpa, arena, place, setting),
    }
    return "";
}

fn change(gpa: Allocator, arena: Allocator, place: Adding.Place, setting: Overview.Setting) ![]const u8 {
    const io = place.io;
    const on = !std.mem.eql(u8, setting.value, "on");
    switch (setting.kind) {
        .remote => {
            try inbox.writeRemote(io, place.in, unixMs(io), pair_command.ownPid(), on);
            if (on and firewall.isInTheWay(io, gpa, place.state)) return "A firewall is on, this lets it through: tachytome remote on";
        },
        .farm => {
            try place.send(arena, .{ .type = "farm", .on = on });
            if (on and !switch_file.read(io, place.daemon, constants.remote_name)) return "Remote is off, a farm needs it on";
        },
        .@"farm-renders", .@"on-restart" => {
            var chosen = options.read(io, place.daemon);
            if (setting.kind == .@"farm-renders") {
                chosen.farm_renders = on;
            } else {
                chosen.on_restart = if (chosen.on_restart == .render) .@"give-back" else .render;
            }
            try options.write(io, place.daemon, chosen);
            try place.send(arena, .{ .type = "options" });
        },
    }
    return "";
}

fn readPairing(place: Adding.Place, arena: Allocator) Panel.Pairing {
    const snapshot = place.readFile(pair_command.Snapshot, arena, constants.pairing_name) orelse return .none;
    return pairingOf(snapshot, Io.Clock.real.now(place.io).toSeconds());
}

/// A daemon that was killed leaves its file, so what ended long ago is nothing.
fn pairingOf(snapshot: pair_command.Snapshot, now_s: i64) Panel.Pairing {
    if (snapshot.request) |request| if (request.incoming and request.id.len == @sizeOf(Ask.Id) and request.number.len == @sizeOf(Ask.Number) and now_s <= request.until + pair_command.until_slack_s) {
        return .{ .request = .{
            .id = request.id[0..@sizeOf(Ask.Id)].*,
            .number = request.number[0..@sizeOf(Ask.Number)].*,
            .name = .of(request.name),
            .is_answered = request.answered,
            .seconds_left = @max(request.until - now_s, 0),
        } };
    };
    const code = snapshot.code orelse return .none;
    const until = snapshot.until orelse return .none;
    if (code.len != constants.pair_code_digits or now_s > until + pair_command.until_slack_s) return .none;
    return .{ .code = .{ .digits = code[0..constants.pair_code_digits].*, .seconds_left = @max(until - now_s, 0) } };
}

/// Keeps the end of a log that got long, in whole lines.
fn dropOldLines(log: *Io.Writer.Allocating) void {
    const text = log.written();
    if (text.len <= constants.panel_log_max_bytes) return;
    // Half, so it doesn't happen on every line.
    const from = text.len - constants.panel_log_max_bytes / 2;
    const start = if (std.mem.findScalarPos(u8, text, from, '\n')) |i| i + 1 else text.len;
    @memmove(text[0 .. text.len - start], text[start..]);
    log.shrinkRetainingCapacity(text.len - start);
}

fn lastLines(text: []const u8, count: usize) []const u8 {
    var start = text.len;
    for (0..count) |_| {
        if (start == 0) break;
        start = if (std.mem.findScalarLast(u8, text[0 .. start - 1], '\n')) |i| i + 1 else 0;
    }
    return text[start..];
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

test "a request a machine sent comes before a code, and neither stays long after its end" {
    const id: Ask.Id = @splat('a');
    var snapshot: pair_command.Snapshot = .{ .code = "654321", .until = 1120, .request = .{ .id = &id, .name = "desk", .number = "123456", .until = 1100, .incoming = true, .answered = false } };
    const asked = pairingOf(snapshot, 1000);
    try std.testing.expectEqualStrings("desk", asked.request.name.slice());
    try std.testing.expectEqual(100, asked.request.seconds_left);
    // One this machine sent is the other one's to answer.
    snapshot.request.?.incoming = false;
    try std.testing.expectEqual(118, pairingOf(snapshot, 1002).code.seconds_left);
    try std.testing.expectEqual(.none, pairingOf(snapshot, 1123));
    try std.testing.expectEqual(.none, pairingOf(.{}, 1000));
}

test "a long log keeps its end in whole lines" {
    var log: Io.Writer.Allocating = .init(std.testing.allocator);
    defer log.deinit();
    for (0..constants.panel_log_max_bytes / 8) |i| try log.writer.print("{d:0>7}\n", .{i});
    dropOldLines(&log);
    try std.testing.expectEqual(constants.panel_log_max_bytes, log.written().len);
    try log.writer.writeAll("last\n");
    dropOldLines(&log);
    try std.testing.expect(log.written().len <= constants.panel_log_max_bytes / 2);
    try std.testing.expectEqual(0, (log.written().len - "last\n".len) % 8);
    try std.testing.expect(std.mem.endsWith(u8, log.written(), "\nlast\n"));
    try std.testing.expectEqualStrings("b\nc\n", lastLines("a\nb\nc\n", 2));
    try std.testing.expectEqualStrings("a\n", lastLines("a\n", 2));
}
