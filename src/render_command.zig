//! `tachytome render`: queues a render of a file, like a player does with a `make` request.

const std = @import("std");
const builtin = @import("builtin");
const cli = @import("cli.zig");
const constants = @import("constants.zig");
const inbox = @import("inbox.zig");
const pair_command = @import("pair_command.zig");
const state_dir = @import("state_dir.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Value = std.json.Value;

/// Printed for arguments that are not understood.
pub const usage_text =
    \\usage: tachytome render <file or URL> [--from <time>] [--to <time>] [--output <name or path>]
    \\                        [--preset <name>]... [--overwrite] [--accept-losses] [<option>=<value>]...
    \\
    \\Times are seconds or 1:23:45.6, the options are those of tachytome.conf, e.g. quality=30.
    \\
;

const failed_exit_code: u8 = 1;

const Error = error{BadArguments} || Allocator.Error;

/// What to render.
const Wish = struct {
    file: []const u8,
    mark_in: ?f64 = null,
    mark_out: ?f64 = null,
    output: ?[]const u8 = null,
    presets: []const []const u8 = &.{},
    options: std.json.ObjectMap = .empty,
    overwrite: bool = false,
    accept_losses: bool = false,
};

/// Runs the command with the arguments after `render`, returns the exit code. Starts a daemon when none runs.
pub fn run(init: std.process.Init, args: []const []const u8) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const wish = parse(arena, args) catch |e| switch (e) {
        error.BadArguments => {
            try Io.File.stderr().writeStreamingAll(io, usage_text);
            return cli.usage_exit_code;
        },
        else => return e,
    };
    const state = try state_dir.resolve(arena, builtin.os.tag, init.environ_map);
    const daemon_path = try Io.Dir.path.join(arena, &.{ state, constants.daemon_dir_name });
    try Io.Dir.cwd().createDirPath(io, daemon_path);
    var dir = try Io.Dir.cwd().openDir(io, daemon_path, .{});
    defer dir.close(io);
    if (!pair_command.daemonRuns(io, init.gpa, dir)) {
        try pair_command.startDaemon(io);
        if (!try pair_command.waitForDaemon(io, init.gpa, dir)) return error.NoDaemon;
    }
    const unix_ms = Io.Clock.real.now(io).toMilliseconds();
    const id = try std.fmt.allocPrint(arena, "render-{d}-{d}", .{ unix_ms, pair_command.ownPid() });
    var in = try dir.openDir(io, constants.in_dir_name, .{});
    defer in.close(io);
    try inbox.write(io, init.gpa, in, unix_ms, pair_command.ownPid(), .{
        .type = "make",
        .id = id,
        .file = wish.file,
        .mark_in = wish.mark_in,
        .mark_out = wish.mark_out,
        .output = wish.output,
        .presets = wish.presets,
        .options = Value{ .object = wish.options },
        .overwrite = wish.overwrite,
        .accept_losses = wish.accept_losses,
        .cwd = try Io.Dir.cwd().realPathFileAlloc(io, ".", arena),
    });
    const answer = try waitForAnswer(init, dir, id);
    const text = try say(arena, answer);
    try (if (answer.ok.?) Io.File.stdout() else Io.File.stderr()).writeStreamingAll(io, text);
    return if (answer.ok.?) 0 else failed_exit_code;
}

const Answer = struct {
    ok: ?bool = null,
    output: []const u8 = "",
    code: []const u8 = "",
    text: []const u8 = "",
    lines: []const []const u8 = &.{},
};

fn waitForAnswer(init: std.process.Init, dir: Io.Dir, id: []const u8) !Answer {
    const io = init.io;
    const arena = init.arena.allocator();
    const name = try std.fmt.allocPrint(arena, "{s}/{s}{s}", .{ constants.answers_dir_name, id, constants.request_ext });
    var is_downloading = false;
    while (true) {
        try io.sleep(.fromMilliseconds(constants.pair_poll_ms), .awake);
        const text = dir.readFileAlloc(io, name, arena, .limited(constants.request_max_bytes)) catch |e| switch (e) {
            error.FileNotFound => {
                if (!pair_command.daemonRuns(io, init.gpa, dir)) return error.DaemonStopped;
                continue;
            },
            else => return e,
        };
        const answer = try std.json.parseFromSliceLeaky(Answer, arena, text, .{ .ignore_unknown_fields = true });
        if (answer.ok != null) return answer;
        if (!pair_command.daemonRuns(io, init.gpa, dir)) return error.DaemonStopped;
        if (!is_downloading) try Io.File.stdout().writeStreamingAll(io, "Downloading...\n");
        is_downloading = true;
    }
}

fn say(arena: Allocator, answer: Answer) ![]const u8 {
    if (answer.ok.?) return std.fmt.allocPrint(arena, "Queued {s}\n", .{answer.output});
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "{s}\n", .{answer.text});
    for (answer.lines) |line| try out.print(arena, "  {s}\n", .{line});
    if (std.mem.eql(u8, answer.code, "exists")) try out.print(arena, "Use --overwrite to replace it\n", .{});
    if (std.mem.eql(u8, answer.code, "losses")) try out.print(arena, "Use --accept-losses to render it anyway\n", .{});
    return out.items;
}

fn parse(arena: Allocator, args: []const []const u8) Error!Wish {
    var wish: Wish = .{ .file = "" };
    var presets: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--overwrite")) {
            wish.overwrite = true;
        } else if (std.mem.eql(u8, arg, "--accept-losses")) {
            wish.accept_losses = true;
        } else if (std.mem.cutPrefix(u8, arg, "--")) |name| {
            i += 1;
            if (i == args.len) return error.BadArguments;
            const value = args[i];
            if (std.mem.eql(u8, name, "from")) {
                wish.mark_in = try seconds(value);
            } else if (std.mem.eql(u8, name, "to")) {
                wish.mark_out = try seconds(value);
            } else if (std.mem.eql(u8, name, "output")) {
                wish.output = value;
            } else if (std.mem.eql(u8, name, "preset")) {
                try presets.append(arena, value);
            } else return error.BadArguments;
        } else if (wish.file.len == 0) {
            wish.file = arg;
        } else {
            const key, const value = std.mem.cutScalar(u8, arg, '=') orelse return error.BadArguments;
            try wish.options.put(arena, key, .{ .string = value });
        }
    }
    if (wish.file.len == 0) return error.BadArguments;
    wish.presets = presets.items;
    return wish;
}

/// `83.5`, `1:23.5` or `1:02:03`.
fn seconds(text: []const u8) error{BadArguments}!f64 {
    var total: f64 = 0;
    var parts = std.mem.splitScalar(u8, text, ':');
    var count: usize = 0;
    while (parts.next()) |part| : (count += 1) {
        if (part.len == 0 or count == 3) return error.BadArguments;
        for (part) |c| if (!std.ascii.isDigit(c) and c != '.') return error.BadArguments;
        total = total * 60 + (std.fmt.parseFloat(f64, part) catch return error.BadArguments);
    }
    return total;
}

test "the arguments are a file, marks, presets and options" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const wish = try parse(arena.allocator(), &.{ "a=b.mkv", "--from", "1:05", "--to", "70.5", "--preset", "one", "quality=30", "--preset", "two", "suffix= x=y", "--overwrite" });
    try std.testing.expectEqualStrings("a=b.mkv", wish.file);
    try std.testing.expectEqual(65, wish.mark_in.?);
    try std.testing.expectEqual(70.5, wish.mark_out.?);
    try std.testing.expectEqualStrings("two", wish.presets[1]);
    try std.testing.expectEqualStrings("30", wish.options.get("quality").?.string);
    try std.testing.expectEqualStrings(" x=y", wish.options.get("suffix").?.string);
    try std.testing.expect(wish.overwrite and !wish.accept_losses);
}

test "arguments that make no sense are refused" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const []const u8{ &.{}, &.{"--overwrite"}, &.{ "a", "b" }, &.{ "a", "--from" }, &.{ "a", "--nope", "1" }, &.{ "a", "--from", "1:" }, &.{ "a", "--to", "-3" }, &.{ "a", "--to", "1:2:3:4" } }) |args| {
        try std.testing.expectError(error.BadArguments, parse(arena.allocator(), args));
    }
}
