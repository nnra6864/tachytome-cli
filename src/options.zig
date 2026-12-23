//! `options.json` in the daemon folder, what `tachytome set` changes. The command writes it and tells the running
//! daemon to read it again. The machine without a client is the one that needs these, so they aren't Tachytome's.

const std = @import("std");
const atomic_file = @import("atomic_file.zig");
const constants = @import("constants.zig");
const log = @import("log.zig");

const Io = std.Io;

/// What happens to a host's render that a restart of this machine interrupted.
pub const OnRestart = enum { render, @"give-back" };

/// Every option with its default. A field is called like its option, with `_` for `-`.
pub const Options = struct {
    /// A farm also renders its hosts' jobs itself.
    farm_renders: bool = false,
    on_restart: OnRestart = .render,
};

/// Lines for `tachytome set` and for a name or value that isn't one.
pub const Value = struct {
    name: []const u8,
    text: []const u8,
    choices: []const u8,
};

const File = struct {
    version: u32 = constants.options_version,
    farm_renders: bool = false,
    on_restart: OnRestart = .render,
};

const file_buffer_size = 512;
const parse_buffer_size = 1024;

/// The stored options. A missing file is the defaults, so is a broken one.
pub fn read(io: Io, daemon_dir: Io.Dir) Options {
    var buf: [file_buffer_size]u8 = undefined;
    const content = daemon_dir.readFile(io, constants.options_name, &buf) catch |e| {
        if (e != error.FileNotFound) log.warn("cannot read {s}: {t}, using the defaults", .{ constants.options_name, e });
        return .{};
    };
    return parse(content) orelse {
        log.warn("{s} is broken, using the defaults", .{constants.options_name});
        return .{};
    };
}

/// Stores them.
pub fn write(io: Io, daemon_dir: Io.Dir, options: Options) !void {
    var buf: [file_buffer_size]u8 = undefined;
    var writer: Io.Writer = .fixed(&buf);
    std.json.Stringify.value(File{ .farm_renders = options.farm_renders, .on_restart = options.on_restart }, .{}, &writer) catch unreachable; // always fits
    writer.writeByte('\n') catch unreachable;
    try atomic_file.write(io, daemon_dir, constants.options_name, writer.buffered());
}

/// Sets the option `name` to `text`. `BadName` or `BadValue` when that isn't one.
pub fn set(options: *Options, name: []const u8, text: []const u8) error{ BadName, BadValue }!void {
    if (std.mem.eql(u8, name, "farm-renders")) {
        options.farm_renders = if (std.mem.eql(u8, text, "on")) true else if (std.mem.eql(u8, text, "off")) false else return error.BadValue;
    } else if (std.mem.eql(u8, name, "on-restart")) {
        options.on_restart = std.meta.stringToEnum(OnRestart, text) orelse return error.BadValue;
    } else return error.BadName;
}

/// Every option as it is set.
pub fn values(options: Options) [2]Value {
    return .{
        .{ .name = "farm-renders", .text = if (options.farm_renders) "on" else "off", .choices = "on|off" },
        .{ .name = "on-restart", .text = @tagName(options.on_restart), .choices = "render|give-back" },
    };
}

fn parse(content: []const u8) ?Options {
    var parse_buf: [parse_buffer_size]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&parse_buf);
    const file = std.json.parseFromSliceLeaky(File, fba.allocator(), content, .{ .ignore_unknown_fields = true }) catch return null;
    if (file.version != constants.options_version) return null;
    return .{ .farm_renders = file.farm_renders, .on_restart = file.on_restart };
}

test "options are stored and read back, a missing or broken file is the defaults" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.expectEqual(Options{}, read(io, tmp.dir));
    var options: Options = .{};
    try set(&options, "farm-renders", "on");
    try set(&options, "on-restart", "give-back");
    try write(io, tmp.dir, options);
    try std.testing.expectEqual(Options{ .farm_renders = true, .on_restart = .@"give-back" }, read(io, tmp.dir));
    for ([_][]const u8{ "", "{\"version\":2}", "{\"version\":1,\"on_restart\":\"later\"}" }) |bad| {
        try tmp.dir.writeFile(io, .{ .sub_path = constants.options_name, .data = bad });
        try std.testing.expectEqual(Options{}, read(io, tmp.dir));
    }
}

test "every option takes each of its choices and nothing else" {
    var options: Options = .{};
    for (values(options)) |value| {
        try std.testing.expectError(error.BadValue, set(&options, value.name, "maybe"));
        var choices = std.mem.splitScalar(u8, value.choices, '|');
        while (choices.next()) |choice| {
            try set(&options, value.name, choice);
            const now = for (values(options)) |v| {
                if (std.mem.eql(u8, v.name, value.name)) break v.text;
            } else unreachable;
            try std.testing.expectEqualStrings(choice, now);
        }
    }
    try std.testing.expectError(error.BadName, set(&options, "farm_renders", "on"));
}
