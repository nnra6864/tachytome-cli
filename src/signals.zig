//! Stop requests. The handlers only set a flag, the main loop checks it.

const std = @import("std");
const builtin = @import("builtin");

var stop_requested = std.atomic.Value(bool).init(false);
var hung_up = std.atomic.Value(bool).init(false);
var continued = std.atomic.Value(bool).init(false);
var finished = std.atomic.Value(bool).init(false);

/// Catches SIGINT and SIGTERM, or Ctrl+C and console close on Windows.
pub fn install() void {
    if (builtin.os.tag == .windows) {
        _ = SetConsoleCtrlHandler(onConsoleEvent, 1);
    } else {
        const action: std.posix.Sigaction = .{
            .handler = .{ .handler = onSignal },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        std.posix.sigaction(.INT, &action, null);
        std.posix.sigaction(.TERM, &action, null);
    }
}

/// For `tachytome` attached to a daemon: Ctrl+C is `takeStop`, a closed terminal or SIGTERM `takeHangup`.
pub fn installAttached() void {
    if (builtin.os.tag == .windows) {
        _ = SetConsoleCtrlHandler(onAttachedConsoleEvent, 1);
    } else {
        const action: std.posix.Sigaction = .{
            .handler = .{ .handler = onAttachedSignal },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        for ([_]std.posix.SIG{ .INT, .TERM, .HUP, .CONT }) |sig| std.posix.sigaction(sig, &action, null);
    }
}

/// True once per Ctrl+C.
pub fn takeStop() bool {
    return stop_requested.swap(false, .acq_rel);
}

/// True once after the terminal closed.
pub fn takeHangup() bool {
    return hung_up.swap(false, .acq_rel);
}

/// True once after the process went on from being suspended.
pub fn takeContinued() bool {
    return continued.swap(false, .acq_rel);
}

/// True once a stop was requested.
pub fn stopRequested() bool {
    return stop_requested.load(.acquire);
}

/// Asks the main loop to stop, as a signal would.
pub fn requestStop() void {
    stop_requested.store(true, .release);
}

/// Tells a waiting Windows console handler that cleanup is done, so the process may end.
pub fn markFinished() void {
    finished.store(true, .release);
}

fn onSignal(_: std.posix.SIG) callconv(.c) void {
    requestStop();
}

fn onAttachedSignal(sig: std.posix.SIG) callconv(.c) void {
    switch (sig) {
        .INT => stop_requested.store(true, .release),
        .CONT => continued.store(true, .release),
        else => hung_up.store(true, .release),
    }
}

const ctrl_c_event = 0;
const ctrl_break_event = 1;
const finish_wait_ms = 4000;
const finish_poll_ms = 20;

extern "kernel32" fn SetConsoleCtrlHandler(handler: ?*const fn (u32) callconv(.winapi) i32, add: i32) callconv(.winapi) i32;
extern "kernel32" fn Sleep(milliseconds: u32) callconv(.winapi) void;

fn onConsoleEvent(event: u32) callconv(.winapi) i32 {
    requestStop();
    // Windows ends the process when this returns for close, logoff and shutdown, so wait for cleanup.
    if (event != ctrl_c_event and event != ctrl_break_event) {
        var waited: u32 = 0;
        while (!finished.load(.acquire) and waited < finish_wait_ms) : (waited += finish_poll_ms) Sleep(finish_poll_ms);
    }
    return 1;
}

// Anything but Ctrl+C is left to Windows, which ends the process. The daemon isn't in this window.
fn onAttachedConsoleEvent(event: u32) callconv(.winapi) i32 {
    if (event != ctrl_c_event and event != ctrl_break_event) return 0;
    requestStop();
    return 1;
}

test "requestStop is seen by stopRequested" {
    stop_requested.store(false, .release);
    defer stop_requested.store(false, .release);
    try std.testing.expect(!stopRequested());
    requestStop();
    try std.testing.expect(stopRequested());
}
