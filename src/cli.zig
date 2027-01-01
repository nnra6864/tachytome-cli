//! The command line: which command a run is.

const std = @import("std");
const device_command = @import("device_command.zig");
const set_command = @import("set_command.zig");
const switch_command = @import("switch_command.zig");

/// What the arguments ask for.
pub const Command = union(enum) {
    daemon: DaemonOptions,
    pair,
    @"switch": switch_command.Wish,
    devices: device_command.Wish,
    set: set_command.Wish,
    /// The arguments after it, `render_command` reads them.
    render: []const []const u8,
    /// Where to get it from, null for where it came from last.
    update: ?[]const u8,
    version,
    usage,
};

/// Options of a daemon run.
pub const DaemonOptions = struct {
    exit_when_idle: bool = false,
};

/// Printed for any argument that is not understood.
pub const usage_text = "usage: tachytome [--exit-when-idle | render <file> ... | pair | remote on|off | farm on|off | set [<option> <value>] | devices | add <address> <code> [<name>] | remove <device> | pause | pause-when-done | resume | pause-queue | resume-queue | update [address] | version]\n";

/// Exit code after `usage_text`.
pub const usage_exit_code: u8 = 2;

/// Reads the arguments after the program name.
pub fn parse(args: []const []const u8) Command {
    if (args.len == 0) return .{ .daemon = .{} };
    if (std.mem.eql(u8, args[0], "render")) return .{ .render = args[1..] };
    if (args.len == 2 and std.mem.eql(u8, args[0], "remote")) {
        if (std.mem.eql(u8, args[1], "on")) return .{ .@"switch" = .{ .remote = true } };
        if (std.mem.eql(u8, args[1], "off")) return .{ .@"switch" = .{ .remote = false } };
    }
    if (args.len == 2 and std.mem.eql(u8, args[0], "farm")) {
        if (std.mem.eql(u8, args[1], "on")) return .{ .@"switch" = .{ .farm = true } };
        if (std.mem.eql(u8, args[1], "off")) return .{ .@"switch" = .{ .farm = false } };
    }
    if ((args.len == 3 or args.len == 4) and std.mem.eql(u8, args[0], "add")) {
        return .{ .devices = .{ .add = .{ .address = args[1], .code = args[2], .name = if (args.len == 4) args[3] else null } } };
    }
    if (args.len == 3 and std.mem.eql(u8, args[0], "set")) return .{ .set = .{ .name = args[1], .value = args[2] } };
    if (args.len == 2 and std.mem.eql(u8, args[0], "remove")) return .{ .devices = .{ .remove = args[1] } };
    if (args.len == 2 and std.mem.eql(u8, args[0], "update")) return .{ .update = args[1] };
    if (args.len > 1) return .usage;
    if (std.mem.eql(u8, args[0], "--exit-when-idle")) return .{ .daemon = .{ .exit_when_idle = true } };
    if (std.mem.eql(u8, args[0], "pair")) return .pair;
    if (std.mem.eql(u8, args[0], "set")) return .{ .set = null };
    if (std.mem.eql(u8, args[0], "devices")) return .{ .devices = .show };
    if (std.mem.eql(u8, args[0], "pause")) return .{ .@"switch" = .{ .pause = .on } };
    if (std.mem.eql(u8, args[0], "pause-when-done")) return .{ .@"switch" = .{ .pause = .when_done } };
    if (std.mem.eql(u8, args[0], "resume")) return .{ .@"switch" = .{ .pause = .off } };
    if (std.mem.eql(u8, args[0], "pause-queue")) return .{ .@"switch" = .{ .queue = .paused } };
    if (std.mem.eql(u8, args[0], "resume-queue")) return .{ .@"switch" = .{ .queue = .running } };
    if (std.mem.eql(u8, args[0], "update")) return .{ .update = null };
    if (std.mem.eql(u8, args[0], "version") or std.mem.eql(u8, args[0], "--version")) return .version;
    return .usage;
}

test "no arguments is a daemon that keeps running" {
    try std.testing.expectEqual(Command{ .daemon = .{ .exit_when_idle = false } }, parse(&.{}));
}

test "--exit-when-idle is a daemon that exits when idle" {
    try std.testing.expectEqual(Command{ .daemon = .{ .exit_when_idle = true } }, parse(&.{"--exit-when-idle"}));
}

test "pair is pair" {
    try std.testing.expectEqual(Command.pair, parse(&.{"pair"}));
}

test "remote takes on or off" {
    try std.testing.expectEqual(Command{ .@"switch" = .{ .remote = true } }, parse(&.{ "remote", "on" }));
    try std.testing.expectEqual(Command{ .@"switch" = .{ .remote = false } }, parse(&.{ "remote", "off" }));
    try std.testing.expectEqual(Command.usage, parse(&.{"remote"}));
    try std.testing.expectEqual(Command.usage, parse(&.{ "remote", "yes" }));
    try std.testing.expectEqual(Command.usage, parse(&.{ "remote", "on", "off" }));
}

test "farm, devices, add and remove take what they need" {
    try std.testing.expectEqual(Command{ .@"switch" = .{ .farm = true } }, parse(&.{ "farm", "on" }));
    try std.testing.expectEqual(Command{ .@"switch" = .{ .farm = false } }, parse(&.{ "farm", "off" }));
    try std.testing.expectEqual(Command{ .devices = .show }, parse(&.{"devices"}));
    try std.testing.expectEqualStrings("123456", parse(&.{ "add", "10.0.0.2", "123456" }).devices.add.code);
    try std.testing.expectEqualStrings("nas", parse(&.{ "add", "10.0.0.2", "123456", "nas" }).devices.add.name.?);
    try std.testing.expectEqualStrings("desk", parse(&.{ "remove", "desk" }).devices.remove);
    try std.testing.expectEqual(Command.usage, parse(&.{"farm"}));
    try std.testing.expectEqual(Command.usage, parse(&.{ "add", "10.0.0.2" }));
}

test "set shows the options or changes one" {
    try std.testing.expectEqual(Command{ .set = null }, parse(&.{"set"}));
    try std.testing.expectEqualStrings("on", parse(&.{ "set", "farm-renders", "on" }).set.?.value);
    try std.testing.expectEqual(Command.usage, parse(&.{ "set", "farm-renders" }));
}

test "pause stops right away or when the render is done, resume goes on" {
    try std.testing.expectEqual(Command{ .@"switch" = .{ .pause = .on } }, parse(&.{"pause"}));
    try std.testing.expectEqual(Command{ .@"switch" = .{ .pause = .when_done } }, parse(&.{"pause-when-done"}));
    try std.testing.expectEqual(Command{ .@"switch" = .{ .pause = .off } }, parse(&.{"resume"}));
    try std.testing.expectEqual(Command{ .@"switch" = .{ .queue = .paused } }, parse(&.{"pause-queue"}));
    try std.testing.expectEqual(Command{ .@"switch" = .{ .queue = .running } }, parse(&.{"resume-queue"}));
    try std.testing.expectEqual(Command.usage, parse(&.{ "pause", "now" }));
}

test "update takes an address or none" {
    try std.testing.expectEqual(Command{ .update = null }, parse(&.{"update"}));
    try std.testing.expectEqualStrings("https://h/x", parse(&.{ "update", "https://h/x" }).update.?);
    try std.testing.expectEqual(Command.usage, parse(&.{ "update", "a", "b" }));
    try std.testing.expectEqual(Command.version, parse(&.{"version"}));
    try std.testing.expectEqual(Command.version, parse(&.{"--version"}));
}

test "anything else is the usage" {
    try std.testing.expectEqual(Command.usage, parse(&.{"--help"}));
    try std.testing.expectEqual(Command.usage, parse(&.{"Pair"}));
    try std.testing.expectEqual(Command.usage, parse(&.{""}));
    try std.testing.expectEqual(Command.usage, parse(&.{ "--exit-when-idle", "pair" }));
    try std.testing.expectEqual(Command.usage, parse(&.{ "pair", "x" }));
    try std.testing.expectEqual(Command.usage, parse(&.{ "--exit-when-idle", "--exit-when-idle" }));
}
