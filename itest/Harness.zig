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

gpa: std.mem.Allocator,
io: std.Io,
tmp: std.testing.TmpDir,
root: []u8,
daemon_dir: []u8,
child: std.process.Child,
client: u32,
sequence: u32 = 0,
stopped: bool = false,

/// Starts `tachytome --exit-when-idle` with a fresh state dir, touches this process's client file and says hello.
pub fn start() !Harness {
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
    const in_dir = try std.fmt.allocPrint(gpa, "{s}/in", .{daemon_dir});
    defer gpa.free(in_dir);
    try std_dir.createDirPath(io, in_dir);
    const clients_dir = try std.fmt.allocPrint(gpa, "{s}/clients", .{daemon_dir});
    defer gpa.free(clients_dir);
    try std_dir.createDirPath(io, clients_dir);

    const child = try spawnDaemon(gpa, io, state_home);

    var h: Harness = .{ .gpa = gpa, .io = io, .tmp = tmp, .root = root, .daemon_dir = daemon_dir, .child = child, .client = client };
    errdefer h.kill();
    try h.touchClient();
    try h.send("hello", "\"ffmpeg\":\"ffmpeg\"");
    return h;
}

fn spawnDaemon(gpa: std.mem.Allocator, io: std.Io, state_home: []const u8) !std.process.Child {
    var env = try std.testing.environ.createMap(gpa);
    defer env.deinit();
    try env.put("XDG_STATE_HOME", state_home);
    return std.process.spawn(io, .{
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
    h.child = try spawnDaemon(h.gpa, h.io, state_home);
    h.stopped = false;
    try h.send("hello", "\"ffmpeg\":\"ffmpeg\"");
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

fn touchClient(h: *Harness) !void {
    const sub = try std.fmt.allocPrint(h.gpa, "{s}/clients/{d}", .{ h.daemon_dir, h.client });
    defer h.gpa.free(sub);
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = sub, .data = "" });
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
    const file = try h.path(name);
    errdefer h.gpa.free(file);
    const source = try std.fmt.allocPrint(h.gpa, "testsrc=size=160x90:rate={d}:duration={d}", .{ clip_fps, secs });
    defer h.gpa.free(source);
    try h.run(&.{ "ffmpeg", "-y", "-v", "error", "-f", "lavfi", "-i", source, "-c:v", "libx264", "-preset", "ultrafast", file });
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

/// The string field `name` of `jobs/<id>.json`, the caller frees it.
pub fn jobFileText(h: *Harness, id: []const u8, name: []const u8) ![]u8 {
    const sub = try std.fmt.allocPrint(h.gpa, "jobs/{s}.json", .{id});
    defer h.gpa.free(sub);
    const text = try h.readDaemonFile(sub);
    defer h.gpa.free(text);
    var parsed = try std.json.parseFromSlice(std.json.Value, h.gpa, text, .{});
    defer parsed.deinit();
    return h.gpa.dupe(u8, stringField(parsed.value, name) orelse "");
}

fn dumpLog(h: *Harness) void {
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
