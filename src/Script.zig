//! Runs Tachytome's Lua on one request. `lua/host.lua` gives it what mpv would, with the functions in here.
//! Blocks for as long as the programs it starts take, so it belongs on its own thread.

const std = @import("std");
const builtin = @import("builtin");
const constants = @import("constants.zig");
const files = @import("lua_files");
const log = @import("log.zig");
const Lua = @import("Lua.zig");
const run_command = @import("run_command.zig");

const Script = @This();
const Allocator = std.mem.Allocator;
const Io = std.Io;

const failed_status = -1;

gpa: Allocator,
io: Io,
/// Set by whoever wants it to end early.
stop: *const std.atomic.Value(bool),
owner: ?*Run,
commands: std.ArrayList(*Command) = .empty,
last_id: u32 = 0,
mutex: Io.Mutex = .init,
/// Signaled when a command ends.
ended: Io.Condition = .init,

/// A program Lua started.
const Command = struct {
    script: *Script,
    id: u32,
    arena: std.heap.ArenaAllocator,
    argv: []const []const u8,
    thread: std.Thread = undefined,
    stop: std.atomic.Value(bool) = .init(false),
    /// Under the script's mutex, `result` is there once it's set.
    is_done: bool = false,
    result: anyerror!std.process.RunResult = error.Unexpected,

    fn work(c: *Command) void {
        const s = c.script;
        c.result = run_command.run(s.gpa, s.io, c.argv, .{ .output_max_bytes = constants.script_output_max_bytes }, &c.stop);
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        c.is_done = true;
        s.ended.signal(s.io);
    }

    /// Waits for it.
    fn destroy(c: *Command) void {
        const gpa = c.script.gpa;
        c.thread.join();
        if (c.result) |result| {
            gpa.free(result.stdout);
            gpa.free(result.stderr);
        } else |_| {}
        c.arena.deinit();
        gpa.destroy(c);
    }
};

/// Where the ffmpeg of a download writes its `-progress`, and how many seconds it gets, 0 when that isn't known.
pub const Download = struct {
    progress_path: []const u8,
    duration: f64,
};

/// One on a thread of its own. It must not move while it runs.
pub const Run = struct {
    thread: ?std.Thread = null,
    stop: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    /// Only once `isDone`.
    answer: anyerror![]u8 = error.Unexpected,
    /// Only once `is_watching`.
    download: Download = undefined,
    is_watching: std.atomic.Value(bool) = .init(false),

    /// Starts it. `request` has to stay until `deinit`.
    pub fn start(r: *Run, gpa: Allocator, io: Io, request: []const u8) std.Thread.SpawnError!void {
        r.thread = try std.Thread.spawn(.{}, work, .{ r, gpa, io, request });
    }

    /// Whether it ended, never for one that didn't start.
    pub fn isDone(r: *const Run) bool {
        return r.done.load(.acquire);
    }

    /// Ends it early, a moment later it is done.
    pub fn requestStop(r: *Run) void {
        r.stop.store(true, .monotonic);
    }

    /// Waits for it and frees its answer.
    pub fn deinit(r: *Run, gpa: Allocator) void {
        const thread = r.thread orelse return;
        thread.join();
        if (r.answer) |text| gpa.free(text) else |_| {}
        if (r.is_watching.load(.acquire)) gpa.free(r.download.progress_path);
    }

    /// The download it waits for, null when there is none.
    pub fn currentDownload(r: *const Run) ?Download {
        return if (r.is_watching.load(.acquire)) r.download else null;
    }

    fn work(r: *Run, gpa: Allocator, io: Io, request: []const u8) void {
        r.answer = Script.runFor(r, gpa, io, request, &r.stop);
        r.done.store(true, .release);
    }
};

/// Gives `request`, JSON text, to Lua and returns the JSON text of its answer, which the caller frees.
/// `stop` ends it with `error.Stopped`, and kills what it started.
pub fn run(gpa: Allocator, io: Io, request: []const u8, stop: *const std.atomic.Value(bool)) ![]u8 {
    return runFor(null, gpa, io, request, stop);
}

fn runFor(owner: ?*Run, gpa: Allocator, io: Io, request: []const u8, stop: *const std.atomic.Value(bool)) ![]u8 {
    var script: Script = .{ .gpa = gpa, .io = io, .stop = stop, .owner = owner };
    defer script.deinit();
    const lua = try Lua.State.open();
    defer lua.close();
    if (!lua.load(files.host, "@host.lua")) return script.fail(lua);
    script.pushFunctions(lua);
    lua.pushString(request);
    lua.pushString(files.json);
    if (!lua.call(3, 1)) return script.fail(lua);
    // Lua may have caught what a stopped command raised.
    if (stop.load(.monotonic)) return error.Stopped;
    return gpa.dupe(u8, lua.string(-1) orelse return error.NoAnswer);
}

fn deinit(script: *Script) void {
    for (script.commands.items) |command| command.stop.store(true, .monotonic);
    for (script.commands.items) |command| command.destroy();
    script.commands.deinit(script.gpa);
}

fn fail(script: *const Script, lua: *Lua.State) error{ Stopped, ScriptFailed } {
    if (script.stop.load(.monotonic)) return error.Stopped;
    log.err("Tachytome's Lua: {s}", .{lua.string(-1) orelse "no reason"});
    return error.ScriptFailed;
}

fn pushFunctions(script: *Script, lua: *Lua.State) void {
    lua.pushTable();
    const functions = .{
        .{ "start", startCommand },
        .{ "wait", waitCommand },
        .{ "kill", killCommand },
        .{ "watch", watch },
        .{ "stat", stat },
        .{ "list", list },
        .{ "file", file },
        .{ "files", fileNames },
        .{ "log", writeLog },
        .{ "time", time },
        .{ "pid", pid },
    };
    inline for (functions) |entry| {
        lua.pushFunction(entry[1], script);
        lua.setField(-2, entry[0]);
    }
}

fn failWith(lua: *Lua.State, reason: []const u8) c_int {
    lua.pushNil();
    lua.pushString(reason);
    return 2;
}

/// `start(args)`: the id of the command, or nil and why there is none.
fn startCommand(lua: *Lua.State) callconv(.c) c_int {
    const script = lua.contextOf(Script);
    const command = script.start(lua) catch |e| return failWith(lua, @errorName(e));
    lua.pushNumber(@floatFromInt(command.id));
    return 1;
}

fn start(script: *Script, lua: *Lua.State) !*Command {
    if (script.stop.load(.monotonic)) return error.Stopped;
    try script.commands.ensureUnusedCapacity(script.gpa, 1);
    const command = try script.gpa.create(Command);
    errdefer script.gpa.destroy(command);
    command.* = .{ .script = script, .id = script.last_id + 1, .arena = .init(script.gpa), .argv = undefined };
    errdefer command.arena.deinit();
    const arena = command.arena.allocator();
    const argv = try arena.alloc([]const u8, lua.length(1));
    if (argv.len == 0) return error.NoProgram;
    for (argv, 1..) |*arg, i| {
        lua.pushItem(1, i);
        arg.* = try arena.dupe(u8, lua.string(-1) orelse "");
        lua.pop(1);
    }
    command.argv = argv;
    command.thread = try std.Thread.spawn(.{}, Command.work, .{command});
    script.last_id = command.id;
    script.commands.appendAssumeCapacity(command);
    return command;
}

/// `wait()`: id, status, stdout, stderr and what went wrong of the next command to end, or nil and why none will.
fn waitCommand(lua: *Lua.State) callconv(.c) c_int {
    const script = lua.contextOf(Script);
    const command = script.takeEnded() catch |e| return failWith(lua, @errorName(e));
    lua.pushNumber(@floatFromInt(command.id));
    if (command.result) |result| {
        lua.pushNumber(switch (result.term) {
            .exited => |code| @floatFromInt(code),
            else => failed_status,
        });
        lua.pushString(result.stdout);
        lua.pushString(result.stderr);
        lua.pushNil();
    } else |e| {
        lua.pushNumber(failed_status);
        lua.pushString("");
        lua.pushString("");
        lua.pushString(switch (e) {
            error.Stopped => "killed",
            // What mpv says about a program that isn't there.
            else => "init",
        });
    }
    command.destroy();
    return 5;
}

fn takeEnded(script: *Script) !*Command {
    script.mutex.lockUncancelable(script.io);
    defer script.mutex.unlock(script.io);
    while (true) {
        if (script.stop.load(.monotonic)) return error.Stopped;
        for (script.commands.items, 0..) |command, i| if (command.is_done) return script.commands.orderedRemove(i);
        if (script.commands.items.len == 0) return error.NothingToWaitFor;
        script.ended.waitTimeout(script.io, &script.mutex, .{ .duration = .{ .raw = .fromMilliseconds(constants.probe_stop_check_ms), .clock = .awake } }) catch |e| switch (e) {
            error.Timeout => {},
            error.Canceled => return error.Stopped,
        };
    }
}

/// `kill(id)`: it still ends, with a `wait`.
fn killCommand(lua: *Lua.State) callconv(.c) c_int {
    const script = lua.contextOf(Script);
    const id = lua.number(1);
    for (script.commands.items) |command| {
        if (@as(f64, @floatFromInt(command.id)) == id) command.stop.store(true, .monotonic);
    }
    return 0;
}

/// `watch(path, duration)`: a download that writes its progress to `path`. Only the first one counts.
fn watch(lua: *Lua.State) callconv(.c) c_int {
    const script = lua.contextOf(Script);
    const owner = script.owner orelse return 0;
    if (owner.is_watching.load(.monotonic)) return 0;
    const path = script.gpa.dupe(u8, lua.string(1) orelse return 0) catch return 0;
    owner.download = .{ .progress_path = path, .duration = lua.number(2) };
    owner.is_watching.store(true, .release);
    return 0;
}

/// `stat(path)`: size, mtime in seconds and whether it's a folder, or nil.
fn stat(lua: *Lua.State) callconv(.c) c_int {
    const script = lua.contextOf(Script);
    const info = Io.Dir.cwd().statFile(script.io, lua.string(1) orelse return 0, .{}) catch return 0;
    lua.pushNumber(@floatFromInt(info.size));
    lua.pushNumber(@floatFromInt(info.mtime.toSeconds()));
    lua.pushBoolean(info.kind == .directory);
    return 3;
}

/// `list(path)`: the names in a folder and for each whether it's a folder, or nil.
fn list(lua: *Lua.State) callconv(.c) c_int {
    const script = lua.contextOf(Script);
    const io = script.io;
    var dir = Io.Dir.cwd().openDir(io, lua.string(1) orelse return 0, .{ .iterate = true }) catch return 0;
    defer dir.close(io);
    lua.pushTable();
    lua.pushTable();
    var it = dir.iterate();
    var count: usize = 0;
    while (it.next(io) catch null) |entry| {
        const kind = switch (entry.kind) {
            .file, .directory => entry.kind,
            // A link counts as what it leads to.
            else => if (dir.statFile(io, entry.name, .{})) |info| info.kind else |_| continue,
        };
        count += 1;
        lua.pushString(entry.name);
        lua.setItem(-3, count);
        lua.pushBoolean(kind == .directory);
        lua.setItem(-2, count);
    }
    return 2;
}

/// `file(name)`: the text of a file in the binary, or nil.
fn file(lua: *Lua.State) callconv(.c) c_int {
    const name = lua.string(1) orelse return 0;
    for (files.tachytome) |entry| {
        if (!std.mem.eql(u8, entry.path, name)) continue;
        lua.pushString(entry.text);
        return 1;
    }
    return 0;
}

/// `files(folder)`: like `list` for one in the binary.
fn fileNames(lua: *Lua.State) callconv(.c) c_int {
    const folder = lua.string(1) orelse return 0;
    var count: usize = 0;
    var last: []const u8 = "";
    for (files.tachytome) |entry| {
        const rest = std.mem.cutPrefix(u8, entry.path, folder) orelse continue;
        const inside = std.mem.cutPrefix(u8, rest, "/") orelse continue;
        const end = std.mem.findScalar(u8, inside, '/');
        const name = inside[0 .. end orelse inside.len];
        // They are sorted, so those of one folder come together.
        if (std.mem.eql(u8, name, last)) continue;
        last = name;
        if (count == 0) {
            lua.pushTable();
            lua.pushTable();
        }
        count += 1;
        lua.pushString(name);
        lua.setItem(-3, count);
        lua.pushBoolean(end != null);
        lua.setItem(-2, count);
    }
    return if (count == 0) 0 else 2;
}

/// `log(level, text)`
fn writeLog(lua: *Lua.State) callconv(.c) c_int {
    const level = std.meta.stringToEnum(log.Level, lua.string(1) orelse "") orelse .info;
    const text = lua.string(2) orelse "";
    switch (level) {
        .info => log.info("{s}", .{text}),
        .warn => log.warn("{s}", .{text}),
        .err => log.err("{s}", .{text}),
    }
    return 0;
}

/// `time()`: seconds of a steady clock.
fn time(lua: *Lua.State) callconv(.c) c_int {
    const script = lua.contextOf(Script);
    lua.pushNumber(@as(f64, @floatFromInt(Io.Clock.awake.now(script.io).toMilliseconds())) / std.time.ms_per_s);
    return 1;
}

/// `pid()`
fn pid(lua: *Lua.State) callconv(.c) c_int {
    lua.pushNumber(@floatFromInt(switch (builtin.os.tag) {
        .linux => std.os.linux.getpid(),
        .windows => std.os.windows.GetCurrentProcessId(),
        else => std.c.getpid(),
    }));
    return 1;
}

const TestRun = struct {
    answer: std.json.Parsed(std.json.Value),
    text: []u8,

    fn ask(request: []const u8) !TestRun {
        const gpa = std.testing.allocator;
        var stop: std.atomic.Value(bool) = .init(false);
        const text = try run(gpa, std.testing.io, request, &stop);
        errdefer gpa.free(text);
        return .{ .text = text, .answer = try std.json.parseFromSlice(std.json.Value, gpa, text, .{}) };
    }

    fn deinit(t: *TestRun) void {
        t.answer.deinit();
        std.testing.allocator.free(t.text);
    }

    fn field(t: *const TestRun, name: []const u8) []const u8 {
        return (t.answer.value.object.get(name) orelse return "").string;
    }
};

test "Tachytome's Lua answers, in the language asked for" {
    var english = try TestRun.ask("{\"type\":\"make\",\"id\":\"a\",\"config\":\"/nonexistent\",\"file\":\"/nonexistent/a.mkv\",\"options\":{\"language\":\"en\",\"nope\":1}}");
    defer english.deinit();
    try std.testing.expectEqualStrings("option", english.field("code"));
    try std.testing.expectEqualStrings("Unknown option 'nope'", english.field("text"));
    var serbian = try TestRun.ask("{\"type\":\"make\",\"id\":\"a\",\"config\":\"/nonexistent\",\"file\":\"/nonexistent/a.mkv\",\"options\":{\"language\":\"sr-Latn\",\"nope\":1}}");
    defer serbian.deinit();
    try std.testing.expectEqualStrings("Nepoznata opcija 'nope'", serbian.field("text"));
}

test "a run that is stopped ends right away" {
    var stop: std.atomic.Value(bool) = .init(true);
    try std.testing.expectError(error.Stopped, run(std.testing.allocator, std.testing.io, "{\"type\":\"make\",\"id\":\"a\",\"config\":\"/nonexistent\",\"file\":\"/nonexistent/a.mkv\"}", &stop));
}
