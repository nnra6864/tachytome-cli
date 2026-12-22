//! The command line: which of the daemon, `pair`, `remote` or the usage text a run is.

const std = @import("std");

/// What the arguments ask for.
pub const Command = union(enum) {
    daemon: DaemonOptions,
    pair,
    /// On or off.
    remote: bool,
    usage,
};

/// Options of a daemon run.
pub const DaemonOptions = struct {
    exit_when_idle: bool = false,
};

/// Printed for any argument that is not understood.
pub const usage_text = "usage: tachytome [--exit-when-idle | pair | remote on|off]\n";

/// Exit code after `usage_text`.
pub const usage_exit_code: u8 = 2;

/// Reads the arguments after the program name.
pub fn parse(args: []const []const u8) Command {
    if (args.len == 0) return .{ .daemon = .{} };
    if (args.len == 2 and std.mem.eql(u8, args[0], "remote")) {
        if (std.mem.eql(u8, args[1], "on")) return .{ .remote = true };
        if (std.mem.eql(u8, args[1], "off")) return .{ .remote = false };
    }
    if (args.len > 1) return .usage;
    if (std.mem.eql(u8, args[0], "--exit-when-idle")) return .{ .daemon = .{ .exit_when_idle = true } };
    if (std.mem.eql(u8, args[0], "pair")) return .pair;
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
    try std.testing.expectEqual(Command{ .remote = true }, parse(&.{ "remote", "on" }));
    try std.testing.expectEqual(Command{ .remote = false }, parse(&.{ "remote", "off" }));
    try std.testing.expectEqual(Command.usage, parse(&.{"remote"}));
    try std.testing.expectEqual(Command.usage, parse(&.{ "remote", "yes" }));
    try std.testing.expectEqual(Command.usage, parse(&.{ "remote", "on", "off" }));
}

test "anything else is the usage" {
    try std.testing.expectEqual(Command.usage, parse(&.{"--help"}));
    try std.testing.expectEqual(Command.usage, parse(&.{"Pair"}));
    try std.testing.expectEqual(Command.usage, parse(&.{""}));
    try std.testing.expectEqual(Command.usage, parse(&.{ "--exit-when-idle", "pair" }));
    try std.testing.expectEqual(Command.usage, parse(&.{ "pair", "x" }));
    try std.testing.expectEqual(Command.usage, parse(&.{ "--exit-when-idle", "--exit-when-idle" }));
}
