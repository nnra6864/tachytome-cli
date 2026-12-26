//! `tachytome pair`: makes sure a daemon runs, asks it for a pairing window, prints the code, asks about a
//! pairing request that comes in, and waits for a host to pair (see "pairing.json" in doc/DESIGN.md).

const std = @import("std");
const builtin = @import("builtin");
const Ask = @import("Ask.zig");
const constants = @import("constants.zig");
const firewall = @import("firewall.zig");
const inbox = @import("inbox.zig");
const pairing_file = @import("pairing_file.zig");
const Screen = @import("Screen.zig");
const state_dir = @import("state_dir.zig");
const status = @import("status.zig");
const switch_file = @import("switch_file.zig");

const Io = std.Io;

/// Exit code when no host paired.
const failed_exit_code: u8 = 1;
const file_max_bytes = 4096;
/// The window is gone a moment after `until`, so a file that still shows it this long after is stale.
pub const until_slack_s: i64 = 2;
/// The line with the code, here and in the attached terminal.
pub const code_format = "Pairing code: {s} (valid for {d} s)";

/// What `pairing.json` holds that this command needs.
pub const Snapshot = struct {
    code: ?[]const u8 = null,
    until: ?i64 = null,
    request: ?Request = null,
    last: ?Last = null,

    pub const Request = struct {
        id: []const u8,
        name: []const u8,
        number: []const u8,
        until: i64 = 0,
        incoming: bool,
        answered: bool,
    };

    pub const Last = struct {
        at: i64,
        name: []const u8,
        ok: bool,
        @"error": ?[]const u8 = null,
    };
};

/// Where this command writes. On a terminal the code stays on the last line and its time counts down.
const Output = struct {
    screen: Screen,
    is_live: bool,

    fn say(output: *Output, text: []const u8) !void {
        try output.screen.show(text, "");
    }
};

/// What to do after reading `pairing.json`.
pub const Step = union(enum) {
    wait,
    window: struct { code: []const u8, seconds_left: i64 },
    /// A host asks to pair.
    request: Snapshot.Request,
    paired: []const u8,
    failed: []const u8,
};

/// Decides from `snapshot` what this run, started at `start_s` (unix seconds), does next.
/// `seen_window` says an open window was shown before.
pub fn decide(snapshot: Snapshot, start_s: i64, now_s: i64, seen_window: bool) Step {
    if (snapshot.last) |last| {
        if (last.at >= start_s) {
            if (last.ok) return .{ .paired = last.name };
            // A request that came to nothing leaves the code open.
            const reason = last.@"error" orelse "failed";
            if (snapshot.request == null and (snapshot.code == null or !isRequestError(reason))) return .{ .failed = reason };
        }
    }
    if (snapshot.request) |request| if (request.incoming) return .{ .request = request };
    const code = snapshot.code orelse return if (seen_window) .{ .failed = "expired" } else .wait;
    const until = snapshot.until orelse return .wait;
    if (now_s > until + until_slack_s) return .{ .failed = "expired" };
    return .{ .window = .{ .code = code, .seconds_left = @max(until - now_s, 0) } };
}

fn isRequestError(reason: []const u8) bool {
    const kinds = [_]pairing_file.Error{ .declined, .expired, .lost };
    for (kinds) |kind| if (std.mem.eql(u8, reason, @tagName(kind))) return true;
    return false;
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

    // Before the code, which only lasts 2 minutes.
    if (switch_file.read(io, dir, constants.remote_name)) try firewall.offer(io, gpa, dir, init.environ_map.get(constants.port_env));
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
    return wait(io, gpa, dir, in_dir, start_s);
}

fn wait(io: Io, gpa: std.mem.Allocator, dir: Io.Dir, in_dir: Io.Dir, start_s: i64) !u8 {
    var out_buffer: [512]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(io, &out_buffer);
    // On Windows the shell has the last line already, it doesn't wait for this.
    const is_live = builtin.os.tag != .windows and try Io.File.stdout().isTty(io);
    var output: Output = .{ .screen = .{ .writer = &out.interface }, .is_live = is_live };
    var question: Question = .{};
    defer question.deinit(io);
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
            const step = decide(snapshot, start_s, now_s, shown_any);
            if (step == .wait or step == .window) try question.close(&output);
            switch (step) {
                .wait => {},
                .window => |w| {
                    if (w.code.len != shown.len) return failed_exit_code;
                    const is_new = !shown_any or !std.mem.eql(u8, &shown, w.code);
                    @memcpy(&shown, w.code);
                    shown_any = true;
                    var buf: [128]u8 = undefined;
                    const line = try std.fmt.bufPrint(&buf, code_format ++ "\n", .{ w.code, w.seconds_left });
                    if (output.is_live) try output.screen.show("", line[0 .. line.len - 1]) else if (is_new) try output.say(line);
                },
                .request => |request| {
                    shown_any = true;
                    try question.ask(io, &output, in_dir, request);
                },
                .paired => |name| {
                    var buf: [constants.name_max_bytes + 32]u8 = undefined;
                    try output.say(try std.fmt.bufPrint(&buf, "Paired with {s}\n", .{name}));
                    return 0;
                },
                .failed => |reason| {
                    var buf: [192]u8 = undefined;
                    try output.say(try std.fmt.bufPrint(&buf, "Not paired: {s}\n", .{pairing_file.describe(reason)}));
                    return failed_exit_code;
                },
            }
        }
        if (!shown_any and Io.Clock.awake.now(io).toMilliseconds() - waited_from_ms > constants.pair_start_wait_ms) {
            try output.say("Not paired: no pairing window\n");
            return failed_exit_code;
        }
        try io.sleep(.fromMilliseconds(constants.pair_poll_ms), .awake);
    }
}

/// The question about a request that came in. Must not move once it was asked.
const Question = struct {
    /// Id of the request on the screen.
    id_buffer: [constants.ask_id_length * 2]u8 = undefined,
    is_shown: bool = false,
    typed: std.atomic.Value(Ask.Answer) = .init(.none),
    /// Started with the first question: a job in a shell's background that reads the terminal is stopped.
    reader: ?Io.Future(void) = null,

    fn deinit(q: *Question, io: Io) void {
        if (q.reader) |*reader| reader.cancel(io);
    }

    /// Asks about `request` once, and passes on what was typed since.
    fn ask(q: *Question, io: Io, output: *Output, in_dir: Io.Dir, request: Snapshot.Request) !void {
        if (request.id.len != q.id_buffer.len) return;
        if (!q.is_shown or !std.mem.eql(u8, &q.id_buffer, request.id)) {
            @memcpy(&q.id_buffer, request.id);
            q.is_shown = true;
            q.typed.store(.none, .monotonic);
            var buf: [constants.name_max_bytes + 128]u8 = undefined;
            try output.say(try std.fmt.bufPrint(&buf, "{s} wants to pair, number: {s}\n", .{ request.name, request.number }));
            if (!can_read_answers) return output.say("Answer it in Tachytome\n");
            try output.say("Does it show the same number? (y/n)\n");
            if (q.reader == null) q.reader = try io.concurrent(readAnswers, .{ q, io });
        }
        const answer = q.typed.swap(.none, .monotonic);
        if (answer == .none) return;
        try inbox.writeAskAnswer(io, in_dir, Io.Clock.real.now(io).toMilliseconds(), ownPid(), &q.id_buffer, answer == .yes);
        if (answer == .yes and !request.answered) {
            var buf: [constants.name_max_bytes + 32]u8 = undefined;
            try output.say(try std.fmt.bufPrint(&buf, "Waiting for {s}\n", .{request.name}));
        }
    }

    /// The request is gone.
    fn close(q: *Question, output: *Output) !void {
        if (!q.is_shown) return;
        q.is_shown = false;
        try output.say("The request ended\n");
    }

    fn readAnswers(q: *Question, io: Io) void {
        var buffer: [128]u8 = undefined;
        var reader = Io.File.stdin().readerStreaming(io, &buffer);
        while (true) {
            // Input that ends or can't be read only means nobody answers here.
            const line = (reader.interface.takeDelimiter('\n') catch return) orelse return;
            q.typed.store(parseAnswer(line), .monotonic);
        }
    }
};

/// The Windows build isn't a console program, the shell doesn't wait for it and keeps the keyboard.
const can_read_answers = builtin.os.tag != .windows;

/// What a typed line says, `.none` when it is neither.
pub fn parseAnswer(line: []const u8) Ask.Answer {
    const text = std.mem.trim(u8, line, " \t\r");
    if (std.ascii.eqlIgnoreCase(text, "y") or std.ascii.eqlIgnoreCase(text, "yes")) return .yes;
    if (std.ascii.eqlIgnoreCase(text, "n") or std.ascii.eqlIgnoreCase(text, "no")) return .no;
    return .none;
}

/// Whether a daemon runs on the state in `dir`.
pub fn daemonRuns(io: Io, gpa: std.mem.Allocator, dir: Io.Dir) bool {
    const text = dir.readFileAlloc(io, constants.status_name, gpa, .limited(file_max_bytes)) catch return false;
    defer gpa.free(text);
    return status.running(gpa, text, Io.Clock.real.now(io).toSeconds()) != null;
}

/// Waits a moment for a daemon that was just started, false when it never ran.
pub fn waitForDaemon(io: Io, gpa: std.mem.Allocator, dir: Io.Dir) !bool {
    const started_ms = Io.Clock.awake.now(io).toMilliseconds();
    while (Io.Clock.awake.now(io).toMilliseconds() - started_ms <= constants.pair_start_wait_ms) {
        if (daemonRuns(io, gpa, dir)) return true;
        try io.sleep(.fromMilliseconds(constants.pair_poll_ms), .awake);
    }
    return false;
}

/// Starts this executable with no arguments, detached: its own process group on POSIX so a closing
/// terminal's Ctrl+C does not reach it, no console window on Windows. Not waited for, it outlives us.
pub fn startDaemon(io: Io) !void {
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

test "a request is asked about, and one that came to nothing leaves the code open" {
    const request: Snapshot.Request = .{ .id = "ab", .name = "desktop", .number = "123456", .incoming = true, .answered = false };
    const open: Snapshot = .{ .code = "654321", .until = test_start + 120 };
    var asked = open;
    asked.request = request;
    try std.testing.expectEqualStrings("123456", decide(asked, test_start, test_start + 5, true).request.number);
    // Also once the code ran out, or after another one that failed.
    asked = .{ .request = request, .last = .{ .at = test_start + 3, .name = "", .ok = false, .@"error" = "lost" } };
    try std.testing.expect(decide(asked, test_start, test_start + 125, true) == .request);
    asked.request.?.incoming = false;
    try std.testing.expect(decide(asked, test_start, test_start + 5, false) == .wait);

    var ended = open;
    ended.last = .{ .at = test_start + 3, .name = "", .ok = false, .@"error" = "declined" };
    try std.testing.expect(decide(ended, test_start, test_start + 5, true) == .window);
    ended.code = null;
    try std.testing.expectEqualStrings("declined", decide(ended, test_start, test_start + 5, true).failed);
}

test "y and n answer, anything else doesn't" {
    try std.testing.expectEqual(.yes, parseAnswer("y"));
    try std.testing.expectEqual(.yes, parseAnswer(" YES\r"));
    try std.testing.expectEqual(.no, parseAnswer("n"));
    try std.testing.expectEqual(.none, parseAnswer(""));
    try std.testing.expectEqual(.none, parseAnswer("123456"));
}

test "the snapshot reads what the daemon writes" {
    const text = "{\"version\":1,\"code\":null,\"until\":null,\"last\":{\"at\":5,\"name\":\"d\",\"address\":\"a:1\",\"ok\":false,\"error\":\"busy\"}}\n";
    var parsed = try std.json.parseFromSlice(Snapshot, std.testing.allocator, text, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expectEqualStrings("busy", parsed.value.last.?.@"error".?);
    try std.testing.expect(parsed.value.code == null);
}
