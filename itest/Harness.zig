//! One daemon in its own state dir, driven through files. Tests `start` it, `submit` and `send` requests,
//! `waitFor` the queue to show something, then `stop` it.

const std = @import("std");
const build_options = @import("build_options");

const Harness = @This();

const timeout_ms: i64 = 30 * 1000;
const poll_ms: i64 = 50;
const stop_timeout_ms: i64 = 10 * 1000;
const request_version = 1;
const sec_per_clip = 1;
const clip_fps = 10;

/// What a job in `queue.json` must look like for `waitFor` to return.
pub const Want = union(enum) {
    state: []const u8,
    claimed_by: u32,
    running_pid,
    error_is: []const u8,
    gone,
};

/// What a `pairing.json` must show for `waitPairing` to return.
pub const PairingWant = union(enum) {
    code,
    request,
    closed,
    paired,
    /// Whether a device waits because its name is taken.
    taken,
    not_taken,
    error_is: []const u8,
};

/// The `finish` of a job with one source.
pub const Finish = struct {
    output: []const u8,
    trash: ?[]const u8 = null,
    trash_sources: bool = false,
    sources: []const struct { path: []const u8, size: u64, duration: f64 },
    duration: f64,
};

const Kind = enum { daemon, daemon_hello, pair_command, terminal, pair_terminal };

gpa: std.mem.Allocator,
io: std.Io,
tmp: std.testing.TmpDir,
root: []u8,
daemon_dir: []u8,
child: std.process.Child,
client: u32,
port: ?u16 = null,
kind: Kind = .daemon_hello,
sequence: u32 = 0,
/// The container the next job sent says its input has, see `submitCuttable`.
cut_from: ?[]const u8 = null,
/// What the daemon does with the next job sent once it's rendered, see `submitFinished`.
finish: ?Finish = null,
stopped: bool = false,

/// Starts `tachytome --exit-when-idle` with a fresh state dir and remote on, touches this process's client file and says hello.
pub fn start() !Harness {
    return begin(null, .daemon_hello);
}

/// Like `start`, listening on `port` instead of 23800, without the hello.
pub fn startOnPort(port: u16) !Harness {
    return begin(port, .daemon);
}

/// Runs `tachytome pair` (listening on `port`) in a fresh state dir with no daemon, its output goes to `pair.out`.
pub fn startPairCommand(port: u16) !Harness {
    return begin(port, .pair_command);
}

/// Runs `tachytome` in a terminal of its own in a fresh state dir with no daemon, its output goes to `pair.out`.
/// Needs `script` of util-linux.
pub fn startInTerminal() !Harness {
    return begin(null, .terminal);
}

/// Like `startInTerminal`, the daemon listens on `port`.
pub fn startInTerminalOnPort(port: u16) !Harness {
    return begin(port, .terminal);
}

/// Like `startPairCommand`, in a terminal of its own.
pub fn startPairInTerminal(port: u16) !Harness {
    return begin(port, .pair_terminal);
}

fn begin(port: ?u16, kind: Kind) !Harness {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    errdefer tmp.cleanup();
    const real = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(real);
    const root = try gpa.dupe(u8, real);
    errdefer gpa.free(root);
    const daemon_dir = try std.fmt.allocPrint(gpa, "{s}/state/tachytome/daemon", .{root});
    errdefer gpa.free(daemon_dir);
    const state_home = try std.fmt.allocPrint(gpa, "{s}/state", .{root});
    defer gpa.free(state_home);

    const client: u32 = @intCast(std.os.linux.getpid());
    const std_dir = std.Io.Dir.cwd();
    try std_dir.createDirPath(io, daemon_dir);
    const remote_path = try std.fmt.allocPrint(gpa, "{s}/remote.json", .{daemon_dir});
    defer gpa.free(remote_path);
    try std_dir.writeFile(io, .{ .sub_path = remote_path, .data = "{\"version\":1,\"on\":true}\n" });
    if (kind == .pair_terminal) {
        // In a terminal it offers to open a firewall that is on.
        const firewall_path = try std.fmt.allocPrint(gpa, "{s}/tachytome/firewall", .{state_home});
        defer gpa.free(firewall_path);
        try std_dir.writeFile(io, .{ .sub_path = firewall_path, .data = "never\n" });
    }
    if (kind != .pair_command) {
        const in_dir = try std.fmt.allocPrint(gpa, "{s}/in", .{daemon_dir});
        defer gpa.free(in_dir);
        try std_dir.createDirPath(io, in_dir);
        const clients_dir = try std.fmt.allocPrint(gpa, "{s}/clients", .{daemon_dir});
        defer gpa.free(clients_dir);
        try std_dir.createDirPath(io, clients_dir);
    }

    var h: Harness = .{ .gpa = gpa, .io = io, .tmp = tmp, .root = root, .daemon_dir = daemon_dir, .child = undefined, .client = client, .port = port, .kind = kind };
    h.child = try h.spawnDaemon(state_home);
    errdefer h.kill();
    if (kind != .pair_command) try h.touchClient();
    if (kind == .daemon_hello) try h.send("hello", "\"ffmpeg\":\"ffmpeg\"");
    return h;
}

fn spawnDaemon(h: *Harness, state_home: []const u8) !std.process.Child {
    var env = try std.testing.environ.createMap(h.gpa);
    defer env.deinit();
    try env.put("XDG_STATE_HOME", state_home);
    // So nothing depends on the configs of whoever runs the tests.
    const config = try h.path("mpv");
    defer h.gpa.free(config);
    try env.put("MPV_HOME", config);
    // For programs of a test, see `fakeYtdlp`.
    const search = try std.fmt.allocPrint(h.gpa, "{s}/bin:{s}", .{ h.root, env.get("PATH") orelse "" });
    defer h.gpa.free(search);
    try env.put("PATH", search);
    var port_buf: [8]u8 = undefined;
    if (h.port) |port| try env.put("TACHYTOME_PORT", try std.fmt.bufPrint(&port_buf, "{d}", .{port}));
    if (h.kind == .pair_command or h.kind == .terminal or h.kind == .pair_terminal) {
        const out_path = try h.path("pair.out");
        defer h.gpa.free(out_path);
        const out = try std.Io.Dir.cwd().createFile(h.io, out_path, .{});
        defer out.close(h.io);
        const in_terminal: []const []const u8 = &.{ "script", "-qefc", if (h.kind == .pair_terminal) build_options.daemon_path ++ " pair" else build_options.daemon_path, "/dev/null" };
        return std.process.spawn(h.io, .{
            .argv = if (h.kind != .pair_command) in_terminal else &.{ build_options.daemon_path, "pair" },
            .environ_map = &env,
            .stdin = .pipe,
            .stdout = .{ .file = out },
            .stderr = .ignore,
        });
    }
    return std.process.spawn(h.io, .{
        .argv = &.{ build_options.daemon_path, "--exit-when-idle" },
        .environ_map = &env,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
}

/// SIGKILLs the daemon (its ffmpeg is left running), starts a new one on the same state dir and says hello.
pub fn restart(h: *Harness) !void {
    h.kill();
    const state_home = try std.fmt.allocPrint(h.gpa, "{s}/state", .{h.root});
    defer h.gpa.free(state_home);
    h.child = try h.spawnDaemon(state_home);
    h.stopped = false;
    if (h.kind == .daemon_hello) try h.send("hello", "\"ffmpeg\":\"ffmpeg\"");
}

/// Sleeps `ms` milliseconds.
pub fn sleep(h: *Harness, ms: i64) !void {
    try h.io.sleep(.fromMilliseconds(ms), .awake);
}

/// True while process `p` exists and is not a zombie, asked of `ps`.
pub fn pidAlive(h: *Harness, p: i64) bool {
    const arg = std.fmt.allocPrint(h.gpa, "{d}", .{p}) catch return false;
    defer h.gpa.free(arg);
    const result = std.process.run(h.gpa, h.io, .{ .argv = &.{ "ps", "-o", "stat=", "-p", arg }, .stdout_limit = .limited(256), .stderr_limit = .limited(256) }) catch return false;
    defer h.gpa.free(result.stdout);
    defer h.gpa.free(result.stderr);
    const stat = std.mem.trim(u8, result.stdout, " \r\n");
    return stat.len > 0 and stat[0] != 'Z';
}

/// Waits up to 5 s for process `p` to be gone.
pub fn waitDead(h: *Harness, p: i64) !void {
    var waited: i64 = 0;
    while (h.pidAlive(p)) : (waited += poll_ms) {
        if (waited > 5000) return error.StillAlive;
        try h.sleep(poll_ms);
    }
}

/// Waits up to 30 s until `jobs/<id>.json` shows more than `bytes` moved in `state`.
pub fn waitMoved(h: *Harness, id: []const u8, state: []const u8, bytes: i64) !void {
    var waited: i64 = 0;
    while (waited < timeout_ms) : (waited += poll_ms) {
        if (h.jobFile(id)) |parsed| {
            defer parsed.deinit();
            const moved = parsed.value.object.get("bytes") orelse .null;
            if (moved == .integer and moved.integer > bytes and std.mem.eql(u8, stringField(parsed.value, "state") orelse "", state)) return;
        } else |_| {}
        try h.sleep(poll_ms);
    }
    h.dumpLog();
    return error.Timeout;
}

/// Waits up to 30 s until `jobs/<id>.json` has progress.
pub fn waitProgress(h: *Harness, id: []const u8) !void {
    var waited: i64 = 0;
    while (waited < timeout_ms) : (waited += poll_ms) {
        if (h.jobFileText(id, "progress")) |text| {
            defer h.gpa.free(text);
            if (text.len > 0) return;
        } else |_| {}
        try h.sleep(poll_ms);
    }
    h.dumpLog();
    return error.Timeout;
}

/// The pid of the ffmpeg that renders the host's job `id` on this device.
pub fn guestPid(h: *Harness, id: []const u8) !i64 {
    const sub = try std.fmt.allocPrint(h.gpa, "work/{s}/job.json", .{id});
    defer h.gpa.free(sub);
    const text = try h.readDaemonFile(sub);
    defer h.gpa.free(text);
    const parsed = try std.json.parseFromSlice(std.json.Value, h.gpa, text, .{});
    defer parsed.deinit();
    const value = parsed.value.object.get("pid") orelse return error.NoPid;
    return if (value == .integer) value.integer else error.NoPid;
}

/// Whether process `p` is stopped by a signal.
pub fn isStopped(h: *Harness, p: i64) !bool {
    const sub = try std.fmt.allocPrint(h.gpa, "/proc/{d}/stat", .{p});
    defer h.gpa.free(sub);
    var buffer: [1024]u8 = undefined;
    const text = try std.Io.Dir.cwd().readFile(h.io, sub, &buffer);
    return std.mem.find(u8, text, ") T ") != null;
}

/// Waits up to 10 s until this device keeps nothing of job `id`.
pub fn waitNoGuest(h: *Harness, id: []const u8) !void {
    const sub = try std.fmt.allocPrint(h.gpa, "{s}/work/{s}", .{ h.daemon_dir, id });
    defer h.gpa.free(sub);
    var waited: i64 = 0;
    while (std.Io.Dir.cwd().access(h.io, sub, .{})) |_| : (waited += poll_ms) {
        if (waited > 10_000) {
            h.dumpLog();
            return error.GuestLeft;
        }
        try h.sleep(poll_ms);
    } else |e| if (e != error.FileNotFound) return e;
}

/// Waits until `text` is in the daemon's log.
pub fn waitLogged(h: *Harness, text: []const u8) !void {
    for (0..100) |_| {
        if (try h.countInLog(text) > 0) return;
        try h.sleep(poll_ms);
    }
    h.dumpLog();
    return error.NotLogged;
}

/// How often `text` is in the daemon's log.
pub fn countInLog(h: *Harness, text: []const u8) !usize {
    const all = h.readDaemonFile("daemon.log") catch |e| switch (e) {
        error.FileNotFound => return 0,
        else => return e,
    };
    defer h.gpa.free(all);
    return std.mem.count(u8, all, text);
}

/// The JSON text of field `name` of job `id` in `queue.json`, "null" if the job or field is missing, the caller frees it.
pub fn queueField(h: *Harness, id: []const u8, name: []const u8) ![]u8 {
    const text = try h.readDaemonFile("queue.json");
    defer h.gpa.free(text);
    var parsed = try std.json.parseFromSlice(std.json.Value, h.gpa, text, .{});
    defer parsed.deinit();
    const job = findJob(parsed.value, id) orelse return h.gpa.dupe(u8, "null");
    const value = job.object.get(name) orelse return h.gpa.dupe(u8, "null");
    return std.json.Stringify.valueAlloc(h.gpa, value, .{});
}

/// The ffmpeg pid of job `id` from `queue.json`.
pub fn jobPid(h: *Harness, id: []const u8) !i64 {
    const text = try h.queueField(id, "pid");
    defer h.gpa.free(text);
    return std.fmt.parseInt(i64, text, 10);
}

/// How many jobs `queue.json` lists with `id`.
pub fn countJobs(h: *Harness, id: []const u8) !usize {
    const text = try h.readDaemonFile("queue.json");
    defer h.gpa.free(text);
    var parsed = try std.json.parseFromSlice(std.json.Value, h.gpa, text, .{});
    defer parsed.deinit();
    var n: usize = 0;
    for (parsed.value.object.get("jobs").?.array.items) |job| {
        if (std.mem.eql(u8, stringField(job, "id") orelse "", id)) n += 1;
    }
    return n;
}

/// Kills a daemon that is still running, then frees everything.
pub fn deinit(h: *Harness) void {
    h.kill();
    if (h.kind == .pair_command or h.kind == .terminal or h.kind == .pair_terminal) h.stopBackground();
    h.gpa.free(h.daemon_dir);
    h.gpa.free(h.root);
    h.tmp.cleanup();
}

fn kill(h: *Harness) void {
    if (h.stopped) return;
    h.stopped = true;
    const child_pid = h.pid();
    std.posix.kill(child_pid, .KILL) catch {};
    var status: i32 = 0;
    _ = std.os.linux.waitpid(child_pid, &status, 0);
}

fn pid(h: *const Harness) std.posix.pid_t {
    return h.child.id.?;
}

/// Marks this client as alive for another 15 s, a claim is lost without it.
pub fn touchClient(h: *Harness) !void {
    const sub = try std.fmt.allocPrint(h.gpa, "{s}/clients/{d}", .{ h.daemon_dir, h.client });
    defer h.gpa.free(sub);
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = sub, .data = "{\"uses\":[]}" });
}

/// Deletes this client's file, as a client that quits does.
pub fn leaveClient(h: *Harness) !void {
    const sub = try std.fmt.allocPrint(h.gpa, "{s}/clients/{d}", .{ h.daemon_dir, h.client });
    defer h.gpa.free(sub);
    try std.Io.Dir.cwd().deleteFile(h.io, sub);
}

/// An absolute path for a file called `name` in the test's temp dir.
pub fn path(h: *Harness, name: []const u8) ![]u8 {
    return std.fmt.allocPrint(h.gpa, "{s}/{s}", .{ h.root, name });
}

/// Makes a tiny h264 clip called `name` with ffmpeg's lavfi, returns its absolute path.
pub fn makeInput(h: *Harness, name: []const u8) ![]u8 {
    return h.makeInputSecs(name, sec_per_clip);
}

/// Like `makeInput`, `secs` long at 10 fps.
pub fn makeInputSecs(h: *Harness, name: []const u8, secs: u32) ![]u8 {
    return h.makeClip(name, secs, "null");
}

/// Like `makeInput`, with the picture of `makeInput` changed by `filter`.
pub fn makeInputWith(h: *Harness, name: []const u8, filter: []const u8) ![]u8 {
    return h.makeClip(name, sec_per_clip, filter);
}

/// Gives the daemon a `yt-dlp` that takes 3 s to "download" `clip`, as the part of a page that starts at 1 s.
pub fn fakeYtdlp(h: *Harness, clip: []const u8) !void {
    const file = try h.path("bin/yt-dlp");
    defer h.gpa.free(file);
    const text = try std.fmt.allocPrint(h.gpa,
        \\#!/bin/sh
        \\while [ $# -gt 0 ]; do case "$1" in -o) out=$2;; --downloader-args) args=$2;; esac; shift; done
        \\printf 'out_time_us=500000\nprogress=continue\n' > "$(echo "$args" | sed 's/.*-progress "\(.*\)"/\1/')"
        \\sleep 3
        \\file="${{out%.%(ext)s}}.mkv"
        \\ffmpeg -v error -y -i "{s}" -c copy -output_ts_offset 1 "$file"
        \\echo "A Page"
        \\echo "$file"
        \\
    , .{clip});
    defer h.gpa.free(text);
    try std.Io.Dir.cwd().createDirPath(h.io, std.Io.Dir.path.dirname(file).?);
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = file, .data = text });
    try h.run(&.{ "chmod", "+x", file });
}

fn makeClip(h: *Harness, name: []const u8, secs: u32, filter: []const u8) ![]u8 {
    const file = try h.path(name);
    errdefer h.gpa.free(file);
    const source = try std.fmt.allocPrint(h.gpa, "testsrc=size=160x90:rate={d}:duration={d},{s}", .{ clip_fps, secs, filter });
    defer h.gpa.free(source);
    try h.run(&.{ "ffmpeg", "-y", "-v", "error", "-f", "lavfi", "-i", source, "-c:v", "libx264", "-preset", "ultrafast", file });
    return file;
}

/// Like `makeInputSecs` but with uncompressed video, about 3.5 MB a second, so moving it takes a while.
pub fn makeBigInput(h: *Harness, name: []const u8, secs: u32) ![]u8 {
    const file = try h.path(name);
    errdefer h.gpa.free(file);
    const source = try std.fmt.allocPrint(h.gpa, "testsrc=size=640x360:rate={d}:duration={d},format=yuv420p", .{ clip_fps, secs });
    defer h.gpa.free(source);
    try h.run(&.{ "ffmpeg", "-y", "-v", "error", "-f", "lavfi", "-i", source, "-c:v", "rawvideo", file });
    return file;
}

fn run(h: *Harness, argv: []const []const u8) !void {
    const result = try std.process.run(h.gpa, h.io, .{ .argv = argv, .stdout_limit = .limited(1 << 20), .stderr_limit = .limited(1 << 20) });
    defer h.gpa.free(result.stdout);
    defer h.gpa.free(result.stderr);
    if (!result.term.success()) {
        std.debug.print("{s} failed: {s}\n", .{ argv[0], result.stderr });
        return error.CommandFailed;
    }
}

/// The number of video frames in `file`, counted by ffprobe.
pub fn countFrames(h: *Harness, file: []const u8) !usize {
    const result = try std.process.run(h.gpa, h.io, .{
        .argv = &.{ "ffprobe", "-v", "error", "-count_frames", "-select_streams", "v:0", "-show_entries", "stream=nb_read_frames", "-of", "csv=p=0", file },
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
    });
    defer h.gpa.free(result.stdout);
    defer h.gpa.free(result.stderr);
    if (!result.term.success()) {
        std.debug.print("ffprobe failed: {s}\n", .{result.stderr});
        return error.CommandFailed;
    }
    return std.fmt.parseInt(usize, std.mem.trim(u8, result.stdout, " \r\n"), 10);
}

/// Fails unless `file` exists.
pub fn expectExists(h: *Harness, file: []const u8) !void {
    try std.Io.Dir.cwd().access(h.io, file, .{});
}

/// Sends a request of `kind`, `fields` is JSON text of its other fields without braces.
pub fn send(h: *Harness, kind: []const u8, fields: []const u8) !void {
    const sep: []const u8 = if (fields.len == 0) "" else ",";
    const body = try std.fmt.allocPrint(h.gpa, "{{\"type\":\"{s}\",\"version\":{d},\"client\":{d}{s}{s}}}", .{ kind, request_version, h.client, sep, fields });
    defer h.gpa.free(body);
    try h.writeRequest(body);
}

/// Sends a `submit` of a job with the given `args` and `input` path, an `encoder` need if given.
pub fn submit(h: *Harness, id: []const u8, args: []const []const u8, input: []const u8, temp: []const u8, encoder: ?[]const u8) !void {
    try h.sendJob("submit", id, args, input, temp, encoder);
}

/// Sends a `replace` of job `id`, same fields as `submit`.
pub fn replace(h: *Harness, id: []const u8, args: []const []const u8, input: []const u8, temp: []const u8) !void {
    try h.sendJob("replace", id, args, input, temp, null);
}

/// Like `submit`, for a job that only needs the first second of its input, whose container is `format` as ffprobe calls it.
pub fn submitCuttable(h: *Harness, id: []const u8, args: []const []const u8, input: []const u8, temp: []const u8, format: []const u8) !void {
    h.cut_from = format;
    defer h.cut_from = null;
    try h.sendJob("submit", id, args, input, temp, null);
}

/// Like `submit`, for a job the daemon moves to `output` itself, trashing `input` with `rm`.
pub fn submitFinished(h: *Harness, id: []const u8, args: []const []const u8, input: []const u8, temp: []const u8, output: []const u8) !void {
    h.finish = .{ .output = output, .trash = "rm", .trash_sources = true, .sources = &.{.{ .path = input, .size = 1000, .duration = sec_per_clip }}, .duration = sec_per_clip };
    defer h.finish = null;
    try h.sendJob("submit", id, args, input, temp, null);
}

/// Sends a `make` of `file` into `output` with a fast encoder and no config, `more` are fields after those.
pub fn make(h: *Harness, id: []const u8, file: []const u8, output: []const u8, more: []const u8) !void {
    const fields = try std.fmt.allocPrint(h.gpa,
        \\"id":"{s}","file":"{s}","output":"{s}","config":"{s}/mpv","options":{{"language":"en","video_encoder":"h264","preset":"ultrafast","space_replacement":" ","trash_source":false}}{s}
    , .{ id, file, output, h.root, more });
    defer h.gpa.free(fields);
    try h.send("make", fields);
}

/// Waits up to 30 s for the answer to the `make` with `id`, which the caller frees.
pub fn waitAnswer(h: *Harness, id: []const u8) ![]u8 {
    const file = try std.fmt.allocPrint(h.gpa, "{s}/answers/{s}.json", .{ h.daemon_dir, id });
    defer h.gpa.free(file);
    try h.waitFile(file, true);
    return std.Io.Dir.cwd().readFileAlloc(h.io, file, h.gpa, .limited(1 << 20));
}

/// Waits up to 30 s until `file` is there, or with `there` false until it's gone.
pub fn waitFile(h: *Harness, file: []const u8, there: bool) !void {
    var waited: i64 = 0;
    while (waited < timeout_ms) : (waited += poll_ms) {
        const is_there = if (h.expectExists(file)) |_| true else |_| false;
        if (is_there == there) return;
        try h.sleep(poll_ms);
    }
    h.dumpLog();
    return error.Timeout;
}

/// Waits up to 30 s until the daemon finished job `id`.
pub fn waitFinished(h: *Harness, id: []const u8) !void {
    var waited: i64 = 0;
    while (waited < timeout_ms) : (waited += poll_ms) {
        const text = try h.queueField(id, "finished");
        defer h.gpa.free(text);
        if (!std.mem.eql(u8, text, "null")) return;
        try h.sleep(poll_ms);
    }
    h.dumpLog();
    return error.Timeout;
}

/// Says that this client uses the file with `key`.
pub fn useFile(h: *Harness, key: []const u8) !void {
    const sub = try std.fmt.allocPrint(h.gpa, "{s}/clients/{d}", .{ h.daemon_dir, h.client });
    defer h.gpa.free(sub);
    const text = try std.fmt.allocPrint(h.gpa, "{{\"uses\":[\"{s}\"]}}", .{key});
    defer h.gpa.free(text);
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = sub, .data = text });
}

fn sendJob(h: *Harness, kind: []const u8, id: []const u8, args: []const []const u8, input: []const u8, temp: []const u8, encoder: ?[]const u8) !void {
    const job = .{
        .type = kind,
        .version = request_version,
        .client = h.client,
        .id = id,
        .owner = h.client,
        .args = args,
        .input = .{ .path = input },
        .temp = temp,
        .needs = if (encoder) |name| .{ .encoder = name } else null,
        .cut_ext = if (h.cut_from != null) ".mkv" else null,
        .settings = if (h.cut_from) |format| .{ .input_file = input, .extract = .{
            .format = format,
            .start = 0,
            .reads_from = 0,
            .reads_to = 0,
            .streams = &.{.{ .type = "video", .time_base = "1/1000" }},
        } } else null,
        .finish = h.finish,
    };
    const body = try std.json.Stringify.valueAlloc(h.gpa, job, .{ .emit_null_optional_fields = false });
    defer h.gpa.free(body);
    try h.writeRequest(body);
}

fn writeRequest(h: *Harness, body: []const u8) !void {
    h.sequence += 1;
    const now_ms = std.Io.Timestamp.now(h.io, .real).toMilliseconds();
    const name = try std.fmt.allocPrint(h.gpa, "{s}/in/{d:0>13}-{d}-{d:0>4}", .{ h.daemon_dir, now_ms, h.client, h.sequence });
    defer h.gpa.free(name);
    const temp = try std.fmt.allocPrint(h.gpa, "{s}.tmp", .{name});
    defer h.gpa.free(temp);
    const final = try std.fmt.allocPrint(h.gpa, "{s}.json", .{name});
    defer h.gpa.free(final);
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = temp, .data = body });
    try std.Io.Dir.renameAbsolute(temp, final, h.io);
}

fn readDaemonFile(h: *Harness, sub: []const u8) ![]u8 {
    const full = try std.fmt.allocPrint(h.gpa, "{s}/{s}", .{ h.daemon_dir, sub });
    defer h.gpa.free(full);
    return std.Io.Dir.cwd().readFileAlloc(h.io, full, h.gpa, .limited(16 * 1024 * 1024));
}

/// Polls `queue.json` until job `id` matches `want`, fails after 30 s or when the job fails unexpectedly.
pub fn waitFor(h: *Harness, id: []const u8, want: Want) !void {
    const started = std.Io.Timestamp.now(h.io, .awake).toMilliseconds();
    while (true) {
        const text = h.readDaemonFile("queue.json") catch |e| switch (e) {
            error.FileNotFound => null,
            else => return e,
        };
        defer if (text) |t| h.gpa.free(t);
        if (text) |t| if (try h.check(t, id, want)) return;
        if (std.Io.Timestamp.now(h.io, .awake).toMilliseconds() - started > timeout_ms) {
            std.debug.print("timeout waiting for job {s}: {any}\nqueue.json: {s}\n", .{ id, want, text orelse "(missing)" });
            h.dumpLog();
            return error.Timeout;
        }
        try h.io.sleep(.fromMilliseconds(poll_ms), .awake);
    }
}

fn check(h: *Harness, text: []const u8, id: []const u8, want: Want) !bool {
    var parsed = try std.json.parseFromSlice(std.json.Value, h.gpa, text, .{});
    defer parsed.deinit();
    const job = findJob(parsed.value, id) orelse return want == .gone and h.sawQueue(parsed.value);
    switch (want) {
        .gone => return false,
        .state => |name| {
            const state = stringField(job, "state") orelse return false;
            if (std.mem.eql(u8, state, name)) return true;
            if (std.mem.eql(u8, state, "failed")) {
                std.debug.print("job {s} failed: {s}\n", .{ id, stringField(job, "error") orelse "?" });
                h.dumpLog();
                return error.JobFailed;
            }
            return false;
        },
        .running_pid => {
            const value = job.object.get("pid") orelse return false;
            return value == .integer;
        },
        .claimed_by => |pid_wanted| {
            const claimed = job.object.get("claimed") orelse return false;
            return claimed == .integer and claimed.integer == pid_wanted;
        },
        .error_is => |name| return std.mem.eql(u8, stringField(job, "error") orelse "", name),
    }
}

fn sawQueue(_: *Harness, queue: std.json.Value) bool {
    return queue == .object and queue.object.contains("jobs");
}

fn findJob(queue: std.json.Value, id: []const u8) ?std.json.Value {
    const jobs = (if (queue == .object) queue.object.get("jobs") else null) orelse return null;
    if (jobs != .array) return null;
    for (jobs.array.items) |job| {
        if (job == .object and std.mem.eql(u8, stringField(job, "id") orelse "", id)) return job;
    }
    return null;
}

fn stringField(obj: std.json.Value, name: []const u8) ?[]const u8 {
    const value = obj.object.get(name) orelse return null;
    return if (value == .string) value.string else null;
}

fn jobFile(h: *Harness, id: []const u8) !std.json.Parsed(std.json.Value) {
    const sub = try std.fmt.allocPrint(h.gpa, "jobs/{s}.json", .{id});
    defer h.gpa.free(sub);
    const text = try h.readDaemonFile(sub);
    defer h.gpa.free(text);
    return std.json.parseFromSlice(std.json.Value, h.gpa, text, .{ .allocate = .alloc_always });
}

/// The string field `name` of `jobs/<id>.json`, the caller frees it.
pub fn jobFileText(h: *Harness, id: []const u8, name: []const u8) ![]u8 {
    const parsed = try h.jobFile(id);
    defer parsed.deinit();
    return h.gpa.dupe(u8, stringField(parsed.value, name) orelse "");
}

/// Prints the daemon's log, for a test that failed.
pub fn dumpLog(h: *Harness) void {
    const text = h.readDaemonFile("daemon.log") catch return;
    defer h.gpa.free(text);
    std.debug.print("daemon.log: {s}\n", .{text});
}

/// Sends SIGTERM and fails if the daemon does not exit within 10 s.
pub fn stop(h: *Harness) !void {
    try std.posix.kill(h.pid(), .TERM);
    const started = std.Io.Timestamp.now(h.io, .awake).toMilliseconds();
    while (true) {
        var status: i32 = 0;
        const done = std.os.linux.waitpid(h.pid(), &status, std.os.linux.W.NOHANG);
        if (done != 0) {
            h.stopped = true;
            return;
        }
        if (std.Io.Timestamp.now(h.io, .awake).toMilliseconds() - started > stop_timeout_ms) {
            h.dumpLog();
            return error.StopTimeout;
        }
        try h.io.sleep(.fromMilliseconds(poll_ms), .awake);
    }
}

fn pairingText(h: *Harness) !?[]u8 {
    return h.readDaemonFile("pairing.json") catch |e| switch (e) {
        error.FileNotFound => null,
        else => return e,
    };
}

fn pairingMatches(value: std.json.Value, want: PairingWant) bool {
    if (value != .object) return false;
    const code = value.object.get("code") orelse return false;
    const last = value.object.get("last") orelse .null;
    switch (want) {
        .code => return code == .string,
        .request => return (value.object.get("request") orelse .null) == .object,
        .taken => return (value.object.get("taken") orelse .null) == .object,
        .not_taken => return (value.object.get("taken") orelse .null) == .null,
        .closed => return code == .null,
        .paired => {
            if (last != .object) return false;
            const ok = last.object.get("ok") orelse return false;
            return ok == .bool and ok.bool;
        },
        .error_is => |name| {
            if (last != .object) return false;
            return std.mem.eql(u8, stringField(last, "error") orelse "", name);
        },
    }
}

/// Polls `pairing.json` until it matches `want`, fails after 30 s.
pub fn waitPairing(h: *Harness, want: PairingWant) !void {
    const started = std.Io.Timestamp.now(h.io, .awake).toMilliseconds();
    while (true) {
        const text = try h.pairingText();
        defer if (text) |t| h.gpa.free(t);
        if (text) |t| {
            var parsed = try std.json.parseFromSlice(std.json.Value, h.gpa, t, .{});
            defer parsed.deinit();
            if (pairingMatches(parsed.value, want)) return;
        }
        if (std.Io.Timestamp.now(h.io, .awake).toMilliseconds() - started > timeout_ms) {
            std.debug.print("timeout waiting for pairing {any}\npairing.json: {s}\n", .{ want, text orelse "(missing)" });
            h.dumpLog();
            return error.Timeout;
        }
        try h.sleep(poll_ms);
    }
}

/// Waits for an open window and returns its code.
pub fn pairingCode(h: *Harness) ![6]u8 {
    try h.waitPairing(.code);
    const text = (try h.pairingText()) orelse return error.NoWindow;
    defer h.gpa.free(text);
    var parsed = try std.json.parseFromSlice(std.json.Value, h.gpa, text, .{});
    defer parsed.deinit();
    const code = stringField(parsed.value, "code") orelse return error.NoWindow;
    if (code.len != 6) return error.NoWindow;
    return code[0..6].*;
}

/// A shown pairing request.
pub const PairingRequest = struct { id: [16]u8, number: [6]u8 };

/// The request `pairing.json` shows.
pub fn pairingRequest(h: *Harness) !PairingRequest {
    const text = (try h.pairingText()) orelse return error.NoRequest;
    defer h.gpa.free(text);
    var parsed = try std.json.parseFromSlice(std.json.Value, h.gpa, text, .{});
    defer parsed.deinit();
    const value = parsed.value.object.get("request") orelse return error.NoRequest;
    const id = stringField(value, "id") orelse return error.NoRequest;
    const number = stringField(value, "number") orelse return error.NoRequest;
    if (id.len != 16 or number.len != 6) return error.NoRequest;
    return .{ .id = id[0..16].*, .number = number[0..6].* };
}

/// Sends `ask` to the device listening on `device_port` of this machine.
pub fn askDevice(h: *Harness, device_port: u16) !void {
    const fields = try std.fmt.allocPrint(h.gpa, "\"address\":\"127.0.0.1:{d}\"", .{device_port});
    defer h.gpa.free(fields);
    try h.send("ask", fields);
}

/// Sends the user's answer to the request `id`.
pub fn answerRequest(h: *Harness, id: []const u8, yes: bool) !void {
    const fields = try std.fmt.allocPrint(h.gpa, "\"id\":\"{s}\",\"yes\":{}", .{ id, yes });
    defer h.gpa.free(fields);
    try h.send("ask_answer", fields);
}

/// Presses `keys` in the terminal.
pub fn press(h: *Harness, keys: []const u8) !void {
    const stdin = h.child.stdin orelse return error.NoInput;
    try stdin.writeStreamingAll(h.io, keys);
}

/// Closes the terminal without a goodbye.
pub fn closeTerminal(h: *Harness) void {
    h.kill();
}

/// The pid in `daemon.json`.
pub fn daemonPid(h: *Harness) !i64 {
    const text = try h.readDaemonFile("daemon.json");
    defer h.gpa.free(text);
    var parsed = try std.json.parseFromSlice(std.json.Value, h.gpa, text, .{});
    defer parsed.deinit();
    return parsed.value.object.get("pid").?.integer;
}

/// Types `line` into `tachytome pair`.
pub fn typeLine(h: *Harness, line: []const u8) !void {
    const stdin = h.child.stdin orelse return error.NoInput;
    try stdin.writeStreamingAll(h.io, line);
    try stdin.writeStreamingAll(h.io, "\n");
}

/// Waits until `tachytome pair` printed `part`, fails after 30 s.
pub fn waitOutput(h: *Harness, part: []const u8) !void {
    const started = std.Io.Timestamp.now(h.io, .awake).toMilliseconds();
    while (true) {
        const out = try h.pairOutput();
        defer h.gpa.free(out);
        if (std.mem.find(u8, out, part) != null) return;
        if (std.Io.Timestamp.now(h.io, .awake).toMilliseconds() - started > timeout_ms) {
            std.debug.print("timeout waiting for \"{s}\", printed: {s}\n", .{ part, out });
            return error.Timeout;
        }
        try h.sleep(poll_ms);
    }
}

/// Sends `pair` to the device listening on `device_port` of this machine.
pub fn pairWith(h: *Harness, device_port: u16, code: []const u8) !void {
    const fields = try std.fmt.allocPrint(h.gpa, "\"address\":\"127.0.0.1:{d}\",\"code\":\"{s}\"", .{ device_port, code });
    defer h.gpa.free(fields);
    try h.send("pair", fields);
}

/// Sends a device list of the one device `name`, listening on `device_port` of this machine.
pub fn listDevice(h: *Harness, name: []const u8, device_port: u16) !void {
    return h.listDevices(name, device_port, 60, false);
}

/// Like `listDevice`, with a `grace` and, `with_local`, this machine as the second device.
pub fn listDevices(h: *Harness, name: []const u8, device_port: u16, grace_s: u32, with_local: bool) !void {
    const local = if (with_local) ",{\"name\":\"local\",\"addresses\":[],\"on\":true}" else "";
    const fields = try std.fmt.allocPrint(h.gpa, "\"grace\":{d},\"unreachable\":\"next\",\"list\":[{{\"name\":\"{s}\",\"addresses\":[\"127.0.0.1:{d}\"],\"on\":true}}{s}]", .{ grace_s, name, device_port, local });
    defer h.gpa.free(fields);
    try h.send("devices", fields);
}

/// Makes this machine a farm that hands jobs to `name`, listening on `device_port`, and renders some itself.
pub fn makeFarm(h: *Harness, name: []const u8, device_port: u16) !void {
    const file = try h.path("state/tachytome/device_list.json");
    defer h.gpa.free(file);
    const text = try std.fmt.allocPrint(h.gpa, "{{\"version\":1,\"list\":[{{\"name\":\"{s}\",\"addresses\":[\"127.0.0.1:{d}\"],\"on\":true}},{{\"name\":\"local\",\"addresses\":[],\"on\":true}}]}}", .{ name, device_port });
    defer h.gpa.free(text);
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = file, .data = text });
    try h.send("farm", "\"on\":true");
}

/// One line of a device list, listening on `port` of this machine.
pub const Listed = struct { name: []const u8, port: u16 };

/// Writes `device_list.json` with these devices and this machine, and has the daemon read it.
pub fn writeList(h: *Harness, devices: []const Listed, local_on: bool) !void {
    var text: std.Io.Writer.Allocating = .init(h.gpa);
    defer text.deinit();
    try text.writer.writeAll("{\"version\":1,\"list\":[");
    for (devices) |device| try text.writer.print("{{\"name\":\"{s}\",\"addresses\":[\"127.0.0.1:{d}\"],\"on\":true}},", .{ device.name, device.port });
    try text.writer.print("{{\"name\":\"local\",\"addresses\":[],\"on\":{}}}]}}", .{local_on});
    const file = try h.path("state/tachytome/device_list.json");
    defer h.gpa.free(file);
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = file, .data = text.written() });
    try h.send("list", "");
}

/// Pairs with the device `d` on `port`, which is called `d_name` here then and calls this one `h_name`. A pair
/// that knows each other already keeps its names.
pub fn introduce(h: *Harness, d: *Harness, port: u16, d_name: []const u8, h_name: []const u8) !void {
    try d.send("pair_code", "");
    const code = try d.pairingCode();
    var address_buf: [32]u8 = undefined;
    try h.command(&.{ "add", try std.fmt.bufPrint(&address_buf, "127.0.0.1:{d}", .{port}), &code }, 0, "Added ");
    try h.nameNew(d_name);
    try d.nameNew(h_name);
}

/// Calls the peer that still has this machine's hostname, which they all share, `name`.
fn nameNew(h: *Harness, name: []const u8) !void {
    var host_buf: [std.posix.HOST_NAME_MAX]u8 = undefined;
    const hostname = try std.posix.gethostname(&host_buf);
    if (try h.hasKeyOf(hostname)) try h.rename(hostname, name);
    var waited: i64 = 0;
    while (!try h.hasKeyOf(name)) : (waited += poll_ms) {
        if (waited > timeout_ms) return error.Timeout;
        try h.sleep(poll_ms);
    }
}

fn hasKeyOf(h: *Harness, name: []const u8) !bool {
    var names = try h.keyNames();
    defer freeNames(h.gpa, &names);
    for (names.items) |file| if (std.mem.eql(u8, std.mem.cutSuffix(u8, file, ".json") orelse file, name)) return true;
    return false;
}

/// Runs `tachytome` with `args` on this machine's state, fails unless it exits with `code` and prints `part`.
pub fn command(h: *Harness, args: []const []const u8, code: u8, part: []const u8) !void {
    var argv: [16][]const u8 = undefined;
    argv[0] = build_options.daemon_path;
    @memcpy(argv[1..][0..args.len], args);
    const state_home = try std.fmt.allocPrint(h.gpa, "{s}/state", .{h.root});
    defer h.gpa.free(state_home);
    var env = try std.testing.environ.createMap(h.gpa);
    defer env.deinit();
    try env.put("XDG_STATE_HOME", state_home);
    const result = try std.process.run(h.gpa, h.io, .{ .argv = argv[0 .. args.len + 1], .environ_map = &env });
    defer h.gpa.free(result.stdout);
    defer h.gpa.free(result.stderr);
    errdefer std.debug.print("{s} printed: {s}{s}\n", .{ args[0], result.stdout, result.stderr });
    try std.testing.expect(std.mem.find(u8, if (code == 0) result.stdout else result.stderr, part) != null or std.mem.find(u8, result.stdout, part) != null);
    try std.testing.expectEqual(code, result.term.exited);
}

/// Sends a device list of the one device `name`, which listens on both `ports` of this machine.
pub fn listTwoPorts(h: *Harness, name: []const u8, ports: [2]u16) !void {
    const fields = try std.fmt.allocPrint(h.gpa, "\"grace\":60,\"unreachable\":\"next\",\"list\":[{{\"name\":\"{s}\",\"addresses\":[\"127.0.0.1:{d}\",\"127.0.0.1:{d}\"],\"on\":true}}]", .{ name, ports[0], ports[1] });
    defer h.gpa.free(fields);
    try h.send("devices", fields);
}

/// Polls `devices.json` until its first device is in `state` and, with `probed`, has said which ffmpeg it has.
/// Fails after 30 s.
pub fn waitDevice(h: *Harness, state: []const u8, probed: bool) !void {
    const started = std.Io.Timestamp.now(h.io, .awake).toMilliseconds();
    while (true) {
        const text = h.readDaemonFile("devices.json") catch |e| switch (e) {
            error.FileNotFound => null,
            else => return e,
        };
        defer if (text) |t| h.gpa.free(t);
        if (text) |t| {
            var parsed = try std.json.parseFromSlice(std.json.Value, h.gpa, t, .{});
            defer parsed.deinit();
            const devices = parsed.value.object.get("devices").?.array.items;
            if (devices.len > 0 and std.mem.eql(u8, stringField(devices[0], "state") orelse "", state) and
                (!probed or stringField(devices[0], "ffmpeg") != null)) return;
        }
        if (std.Io.Timestamp.now(h.io, .awake).toMilliseconds() - started > timeout_ms) {
            std.debug.print("timeout waiting for a device to be {s}\ndevices.json: {s}\n", .{ state, text orelse "(missing)" });
            h.dumpLog();
            return error.Timeout;
        }
        try h.sleep(poll_ms);
    }
}

/// Waits up to 30 s until `devices.json` has every one of `parts`.
pub fn waitDevicesFile(h: *Harness, parts: []const []const u8) !void {
    var waited: i64 = 0;
    while (waited < timeout_ms) : (waited += poll_ms) {
        const text = h.readDaemonFile("devices.json") catch |e| switch (e) {
            error.FileNotFound => null,
            else => return e,
        };
        defer if (text) |t| h.gpa.free(t);
        const has_all = for (parts) |part| {
            if (std.mem.find(u8, text orelse break false, part) == null) break false;
        } else true;
        if (has_all) return;
        try h.sleep(poll_ms);
    }
    h.dumpLog();
    return error.Timeout;
}

/// Sends a `rename` of the device or host `name` to `to`.
pub fn rename(h: *Harness, name: []const u8, to: []const u8) !void {
    const fields = try std.fmt.allocPrint(h.gpa, "\"name\":\"{s}\",\"to\":\"{s}\"", .{ name, to });
    defer h.gpa.free(fields);
    try h.send("rename", fields);
}

/// Waits up to 30 s until the device at `index` in `devices.json` is called `name` and is in `state`.
pub fn waitDeviceNamed(h: *Harness, index: usize, name: []const u8, state: []const u8) !void {
    var waited: i64 = 0;
    while (waited < timeout_ms) : (waited += poll_ms) {
        const text = h.readDaemonFile("devices.json") catch |e| switch (e) {
            error.FileNotFound => {
                try h.sleep(poll_ms);
                continue;
            },
            else => return e,
        };
        defer h.gpa.free(text);
        const parsed = try std.json.parseFromSlice(std.json.Value, h.gpa, text, .{});
        defer parsed.deinit();
        const devices = parsed.value.object.get("devices").?.array.items;
        if (devices.len > index and std.mem.eql(u8, stringField(devices[index], "name") orelse "", name) and
            std.mem.eql(u8, stringField(devices[index], "state") orelse "", state)) return;
        try h.sleep(poll_ms);
    }
    h.dumpLog();
    return error.Timeout;
}

/// Waits up to 10 s for `keys/` to be empty.
pub fn waitNoKeys(h: *Harness) !void {
    var waited: i64 = 0;
    while (true) : (waited += poll_ms) {
        var names = try h.keyNames();
        defer freeNames(h.gpa, &names);
        if (names.items.len == 0) return;
        if (waited > 10_000) {
            h.dumpLog();
            return error.KeysLeft;
        }
        try h.sleep(poll_ms);
    }
}

/// The names of the files in `keys/`, the caller frees the list and each name.
pub fn keyNames(h: *Harness) !std.ArrayList([]u8) {
    var names: std.ArrayList([]u8) = .empty;
    errdefer freeNames(h.gpa, &names);
    const sub = try std.fmt.allocPrint(h.gpa, "{s}/keys", .{h.daemon_dir});
    defer h.gpa.free(sub);
    var dir = std.Io.Dir.cwd().openDir(h.io, sub, .{ .iterate = true }) catch |e| switch (e) {
        error.FileNotFound => return names,
        else => return e,
    };
    defer dir.close(h.io);
    var it = dir.iterate();
    while (try it.next(h.io)) |entry| {
        if (entry.kind != .file) continue;
        try names.append(h.gpa, try h.gpa.dupe(u8, entry.name));
    }
    return names;
}

/// Frees what `keyNames` returned.
pub fn freeNames(gpa: std.mem.Allocator, names: *std.ArrayList([]u8)) void {
    for (names.items) |name| gpa.free(name);
    names.deinit(gpa);
}

/// The psk (64 hex characters) in key file `name`, the caller frees it.
pub fn keyPsk(h: *Harness, name: []const u8) ![]u8 {
    const sub = try std.fmt.allocPrint(h.gpa, "keys/{s}", .{name});
    defer h.gpa.free(sub);
    const text = try h.readDaemonFile(sub);
    defer h.gpa.free(text);
    var parsed = try std.json.parseFromSlice(std.json.Value, h.gpa, text, .{});
    defer parsed.deinit();
    const psk = stringField(parsed.value, "psk") orelse return error.BadKey;
    if (psk.len != 64) return error.BadKey;
    return h.gpa.dupe(u8, psk);
}

/// True if a TCP connection to `port` on loopback succeeds.
pub fn canConnect(h: *Harness, port: u16) bool {
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    const stream = address.connect(h.io, .{ .mode = .stream }) catch return false;
    stream.close(h.io);
    return true;
}

/// Waits up to 5 s for `port` to accept connections.
pub fn waitPortOpen(h: *Harness, port: u16) !void {
    var waited: i64 = 0;
    while (!h.canConnect(port)) : (waited += poll_ms) {
        if (waited > 5000) return error.PortClosed;
        try h.sleep(poll_ms);
    }
}

/// Waits for `tachytome pair` to exit and returns its exit code, fails after 30 s.
pub fn waitExit(h: *Harness) !u8 {
    const started = std.Io.Timestamp.now(h.io, .awake).toMilliseconds();
    while (true) {
        var status: i32 = 0;
        const done = std.os.linux.waitpid(h.pid(), &status, std.os.linux.W.NOHANG);
        if (done != 0) {
            h.stopped = true;
            return std.os.linux.W.EXITSTATUS(@bitCast(status));
        }
        if (std.Io.Timestamp.now(h.io, .awake).toMilliseconds() - started > timeout_ms) return error.Timeout;
        try h.sleep(poll_ms);
    }
}

/// What `tachytome pair` printed, the caller frees it.
pub fn pairOutput(h: *Harness) ![]u8 {
    const full = try h.path("pair.out");
    defer h.gpa.free(full);
    return std.Io.Dir.cwd().readFileAlloc(h.io, full, h.gpa, .limited(64 * 1024));
}

/// Stops the daemon `tachytome pair` started in the background, found through `daemon.json`.
pub fn stopBackground(h: *Harness) void {
    const text = h.readDaemonFile("daemon.json") catch return;
    defer h.gpa.free(text);
    var parsed = std.json.parseFromSlice(std.json.Value, h.gpa, text, .{}) catch return;
    defer parsed.deinit();
    const value = parsed.value.object.get("pid") orelse return;
    if (value != .integer) return;
    const background: std.posix.pid_t = @intCast(value.integer);
    std.posix.kill(background, .TERM) catch return;
    h.waitDead(value.integer) catch std.posix.kill(background, .KILL) catch {};
}
