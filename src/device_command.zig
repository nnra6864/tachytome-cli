//! `tachytome add`, `remove` and `devices`: the device list from the terminal, for a machine without mpv like the
//! one in the middle of a farm.

const std = @import("std");
const builtin = @import("builtin");
const constants = @import("constants.zig");
const device_list = @import("device_list.zig");
const inbox = @import("inbox.zig");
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

/// The parts of `pairing.json` that say how it went.
const Paired = struct {
    taken: ?struct { name: []const u8 } = null,
    last: ?Last = null,

    const Last = struct {
        at: i64,
        name: []const u8,
        address: ?[]const u8 = null,
        ok: bool,
        @"error": ?[]const u8 = null,

        fn eql(a: Last, b: Last) bool {
            return a.at == b.at and a.ok == b.ok and std.mem.eql(u8, a.name, b.name);
        }
    };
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
    state: Io.Dir,
    daemon: Io.Dir,
    in: Io.Dir,

    fn send(c: *const Command, message: anytype) !void {
        try inbox.write(c.io, c.arena, c.in, Io.Clock.real.now(c.io).toMilliseconds(), pair_command.ownPid(), message);
    }

    fn say(c: *const Command, comptime fmt: []const u8, args: anytype) !void {
        try Io.File.stdout().writeStreamingAll(c.io, try std.fmt.allocPrint(c.arena, fmt, args));
    }

    /// Null when it isn't there or can't be read yet.
    fn readFile(c: *const Command, comptime T: type, name: []const u8) ?T {
        const text = c.daemon.readFileAlloc(c.io, name, c.arena, .limited(constants.device_list_max_bytes)) catch return null;
        return std.json.parseFromSliceLeaky(T, c.arena, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch null;
    }

    fn save(c: *const Command, list: []const @import("Devices.zig").Entry) !void {
        try device_list.write(c.arena, c.io, c.state, list);
        try c.send(.{ .type = "list" });
    }

    fn add(c: *const Command, address: []const u8, code: []const u8, wanted: ?[]const u8) !u8 {
        if (wanted) |name| if (!pairing.validName(name) or std.mem.eql(u8, name, constants.local_device_name)) {
            try c.say("A name has only letters, digits, . _ and -, and isn't {s}\n", .{constants.local_device_name});
            return failed_exit_code;
        };
        // Read first, so a broken list is found before anything pairs.
        const list = try device_list.read(c.arena, c.io, c.state);
        var before = if (c.readFile(Paired, constants.pairing_name)) |paired| paired.last else null;
        var tries: usize = 0;
        try c.send(.{ .type = "pair", .address = address, .code = code });
        const started_ms = Io.Clock.awake.now(c.io).toMilliseconds();
        while (Io.Clock.awake.now(c.io).toMilliseconds() - started_ms < constants.add_wait_ms) {
            try c.io.sleep(.fromMilliseconds(constants.pair_poll_ms), .awake);
            const paired = c.readFile(Paired, constants.pairing_name) orelse continue;
            const last = paired.last orelse continue;
            // One without an address is a host that paired with this machine.
            if (last.address == null or (before != null and before.?.eql(last))) continue;
            if (last.ok) {
                const name = wanted orelse last.name;
                if (!std.mem.eql(u8, name, last.name)) try c.send(.{ .type = "rename", .name = last.name, .to = name });
                try c.save(try device_list.with(c.arena, list, name, address));
                try c.say("Added {s}\n", .{name});
                return 0;
            }
            if (paired.taken) |taken| {
                // Containers and phones often share one name, nobody has to pick another.
                tries += 1;
                if (tries > constants.add_name_tries or (tries > 1 and wanted != null)) {
                    try c.send(.{ .type = "pair_drop" });
                    try c.say("Not added: another device is called {s}\n", .{wanted orelse taken.name});
                    return failed_exit_code;
                }
                before = last;
                try c.send(.{ .type = "pair_keep", .to = wanted orelse try std.fmt.allocPrint(c.arena, "{s}-{d}", .{ taken.name, tries + 1 }) });
                continue;
            }
            try c.say("Not added: {s}\n", .{pairing_file.describe(last.@"error" orelse "failed")});
            return failed_exit_code;
        }
        try c.say("Not added: no answer\n", .{});
        return failed_exit_code;
    }

    fn remove(c: *const Command, name: []const u8) !u8 {
        const list = try device_list.read(c.arena, c.io, c.state);
        const rest = if (std.mem.eql(u8, name, constants.local_device_name)) null else try device_list.without(c.arena, list, name);
        if (rest == null) {
            try c.say("No device {s}\n", .{name});
            return failed_exit_code;
        }
        // While the daemon still knows its address, so the device hears of it too.
        try c.send(.{ .type = "unpair", .name = name });
        try c.save(rest.?);
        try c.say("Removed {s}\n", .{name});
        return 0;
    }

    fn show(c: *const Command) !u8 {
        // One that just started has not written it yet.
        const started_ms = Io.Clock.awake.now(c.io).toMilliseconds();
        const shown = while (true) {
            if (c.readFile(Shown, constants.devices_name)) |shown| if (shown.devices.len > 0) break shown;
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
    const command: Command = .{ .arena = arena, .io = io, .state = state, .daemon = daemon, .in = in };
    switch (wish) {
        .add => |device| return command.add(device.address, device.code, device.name),
        .remove => |name| return command.remove(name),
        .show => {
            // The daemon reads the list by itself only on a farm.
            try command.send(.{ .type = "list" });
            return command.show();
        },
    }
}
