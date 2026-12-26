//! `tachytome add`, `remove` and `devices`: the device list from the terminal, for a machine without mpv like the
//! one in the middle of a farm.

const std = @import("std");
const builtin = @import("builtin");
const Adding = @import("Adding.zig");
const constants = @import("constants.zig");
const device_list = @import("device_list.zig");
const pair_command = @import("pair_command.zig");
const pairing = @import("pairing.zig");
const pairing_file = @import("pairing_file.zig");
const state_dir = @import("state_dir.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

const failed_exit_code: u8 = 1;

/// What to do with the list.
pub const Wish = union(enum) {
    /// `code` is the one `tachytome pair` shows on that machine, `name` what to call it if not by its own.
    add: struct { address: []const u8, code: []const u8, name: ?[]const u8 = null },
    remove: []const u8,
    show,
};

const Shown = struct {
    devices: []const struct {
        name: []const u8,
        address: ?[]const u8 = null,
        state: []const u8,
        version: ?[]const u8 = null,
        warning: ?[]const u8 = null,
    },
};

const Command = struct {
    arena: Allocator,
    io: Io,
    place: Adding.Place,

    fn say(c: *const Command, comptime fmt: []const u8, args: anytype) !void {
        try Io.File.stdout().writeStreamingAll(c.io, try std.fmt.allocPrint(c.arena, fmt, args));
    }

    fn add(c: *const Command, address: []const u8, code: []const u8, wanted: ?[]const u8) !u8 {
        if (wanted) |name| if (!pairing.validName(name) or std.mem.eql(u8, name, constants.local_device_name)) {
            try c.say("A name has only letters, digits, . _ and -, and isn't {s}\n", .{constants.local_device_name});
            return failed_exit_code;
        };
        var adding: Adding = try .start(c.place, c.arena, address, code, wanted);
        const result = while (true) {
            try c.io.sleep(.fromMilliseconds(constants.pair_poll_ms), .awake);
            if (try adding.poll(c.arena)) |result| break result;
        };
        try c.say("{s}", .{try result.text(c.arena)});
        return if (result == .added) 0 else failed_exit_code;
    }

    fn remove(c: *const Command, name: []const u8) !u8 {
        const list = try device_list.read(c.arena, c.io, c.place.state);
        const rest = if (std.mem.eql(u8, name, constants.local_device_name)) null else try device_list.without(c.arena, list, name);
        if (rest == null) {
            try c.say("No device {s}\n", .{name});
            return failed_exit_code;
        }
        // While the daemon still knows its address, so the device hears of it too.
        try c.place.send(c.arena, .{ .type = "unpair", .name = name });
        try c.place.save(c.arena, rest.?);
        try c.say("Removed {s}\n", .{name});
        return 0;
    }

    fn show(c: *const Command) !u8 {
        // One that just started has not written it yet.
        const started_ms = Io.Clock.awake.now(c.io).toMilliseconds();
        const shown = while (true) {
            if (c.place.readFile(Shown, c.arena, constants.devices_name)) |shown| if (shown.devices.len > 0) break shown;
            if (Io.Clock.awake.now(c.io).toMilliseconds() - started_ms > constants.pair_start_wait_ms) return failed_exit_code;
            try c.io.sleep(.fromMilliseconds(constants.pair_poll_ms), .awake);
        };
        var width: usize = 0;
        for (shown.devices) |device| width = @max(width, device.name.len);
        for (shown.devices) |device| {
            const warning = device.warning orelse "";
            try c.say("{[name]s: <[width]}  {[state]s: <8}  {[more]s}\n", .{
                .name = device.name,
                .width = width,
                .state = device.state,
                .more = if (warning.len == 0) device.version orelse "" else pairing_file.describe(warning),
            });
        }
        return 0;
    }
};

/// Runs the command, returns the exit code. Starts a daemon when none runs.
pub fn run(init: std.process.Init, wish: Wish) !u8 {
    const io = init.io;
    var arena_state: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const state_path = try state_dir.resolve(arena, builtin.os.tag, init.environ_map);
    try Io.Dir.cwd().createDirPath(io, state_path);
    var state = try Io.Dir.cwd().openDir(io, state_path, .{});
    defer state.close(io);
    try state.createDirPath(io, constants.daemon_dir_name);
    var daemon = try state.openDir(io, constants.daemon_dir_name, .{});
    defer daemon.close(io);
    if (!pair_command.daemonRuns(io, init.gpa, daemon)) {
        try pair_command.startDaemon(io);
        if (!try pair_command.waitForDaemon(io, init.gpa, daemon)) return error.NoDaemon;
    }
    var in = try daemon.openDir(io, constants.in_dir_name, .{});
    defer in.close(io);
    const command: Command = .{ .arena = arena, .io = io, .place = .{ .io = io, .state = state, .daemon = daemon, .in = in } };
    switch (wish) {
        .add => |device| return command.add(device.address, device.code, device.name),
        .remove => |name| return command.remove(name),
        .show => {
            // The daemon reads the list by itself only on a farm.
            try command.place.send(arena, .{ .type = "list" });
            return command.show();
        },
    }
}
