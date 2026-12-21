//! Decides when a daemon that Tachytome started has had nothing to do for long enough to exit.

const std = @import("std");
const constants = @import("constants.zig");

const Idle = @This();

enabled: bool,
since_ms: ?i64 = null,

/// Stops the idle exit for good, what a plain `tachytome` asks with `stay`.
pub fn stay(idle: *Idle) void {
    idle.enabled = false;
    idle.since_ms = null;
}

/// True once the daemon was idle (no client, no job) for `constants.idle_exit_ms`. `now_ms` is any steady clock.
pub fn shouldExit(idle: *Idle, now_ms: i64, busy: bool) bool {
    if (!idle.enabled) return false;
    if (busy) {
        idle.since_ms = null;
        return false;
    }
    const since = idle.since_ms orelse {
        idle.since_ms = now_ms;
        return false;
    };
    return now_ms - since >= constants.idle_exit_ms;
}

test "exits after 60 seconds of nothing to do" {
    var idle: Idle = .{ .enabled = true };
    try std.testing.expect(!idle.shouldExit(1000, false));
    try std.testing.expect(!idle.shouldExit(60_999, false));
    try std.testing.expect(idle.shouldExit(61_000, false));
}

test "anything busy restarts the wait" {
    var idle: Idle = .{ .enabled = true };
    try std.testing.expect(!idle.shouldExit(0, false));
    try std.testing.expect(!idle.shouldExit(50_000, true));
    try std.testing.expect(!idle.shouldExit(70_000, false));
    try std.testing.expect(!idle.shouldExit(129_999, false));
    try std.testing.expect(idle.shouldExit(130_000, false));
}

test "stay turns the exit off" {
    var idle: Idle = .{ .enabled = true };
    try std.testing.expect(!idle.shouldExit(0, false));
    idle.stay();
    try std.testing.expect(!idle.shouldExit(1_000_000, false));
}

test "a daemon without the flag never exits" {
    var idle: Idle = .{ .enabled = false };
    try std.testing.expect(!idle.shouldExit(0, false));
    try std.testing.expect(!idle.shouldExit(1_000_000, false));
}
