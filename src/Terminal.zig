//! The terminal `tachytome` was started in, read key by key. The Windows build isn't a console program, a shell
//! doesn't wait for it and keeps the keyboard, so there it opens a window of its own.

const std = @import("std");
const builtin = @import("builtin");
const console = @import("console.zig");
const signals = @import("signals.zig");

const Terminal = @This();
const Io = std.Io;
const posix = std.posix;
const windows = std.os.windows;
const is_windows = builtin.os.tag == .windows;

/// What the user did.
pub const Event = enum {
    none,
    detach,
    pause,
    pause_queue,
    cancel,
    wait,
    escape,
    interrupt,
    closed,
    /// It was suspended, this isn't a key.
    @"resume",
};

const State = if (is_windows) windows.HANDLE else posix.termios;

/// The keyboard on Windows, the terminal's own mode elsewhere.
state: State,

extern "c" fn getpgrp() c_int;
extern "c" fn tcgetpgrp(fd: c_int) c_int;
extern "kernel32" fn WaitForSingleObject(handle: windows.HANDLE, milliseconds: u32) callconv(.winapi) u32;
extern "kernel32" fn ReadConsoleInputW(input: windows.HANDLE, records: [*]InputRecord, length: u32, read: *u32) callconv(.winapi) c_int;

const wait_object_0 = 0;
const key_event = 1;

const InputRecord = extern struct {
    kind: u16,
    event: extern union {
        key: extern struct {
            down: c_int,
            repeat: u16,
            key_code: u16,
            scan_code: u16,
            char: u16,
            control: u32,
        },
        // The union is as large as its largest member, a mouse event.
        size: [4]u32,
    },
};

/// Takes the terminal over, null without one: output that is redirected, autostart, a job in a shell's background.
pub fn open(io: Io) !?Terminal {
    if (is_windows) return .{ .state = console.openWindow() orelse return null };
    if (!try Io.File.stdout().isTty(io)) return null;
    if (!isInForeground()) return null;
    var terminal: Terminal = .{ .state = try posix.tcgetattr(posix.STDIN_FILENO) };
    try terminal.takeKeys();
    return terminal;
}

/// Gives the terminal back as it was.
pub fn close(terminal: *const Terminal) void {
    if (is_windows) return;
    // A terminal that is gone needs nothing back.
    posix.tcsetattr(posix.STDIN_FILENO, .NOW, terminal.state) catch {};
}

fn takeKeys(terminal: *const Terminal) !void {
    var mode = terminal.state;
    mode.lflag.ICANON = false;
    mode.lflag.ECHO = false;
    mode.cc[@backingInt(posix.V.MIN)] = 1;
    mode.cc[@backingInt(posix.V.TIME)] = 0;
    try posix.tcsetattr(posix.STDIN_FILENO, .NOW, mode);
}

/// Waits up to `timeout_ms` for a key. Call `signals.installAttached` before, Ctrl+C and a closed terminal come from there.
pub fn read(terminal: *const Terminal, timeout_ms: u31) !Event {
    const key = if (is_windows) terminal.readWindows(timeout_ms) else try readPosix(timeout_ms);
    if (signals.takeHangup()) return .closed;
    if (signals.takeStop()) return .interrupt;
    // The shell had the terminal while this was suspended.
    if (!is_windows and signals.takeContinued()) {
        try terminal.takeKeys();
        return .@"resume";
    }
    return key;
}

fn readPosix(timeout_ms: u31) !Event {
    var fds = [_]posix.pollfd{.{ .fd = posix.STDIN_FILENO, .events = posix.POLL.IN, .revents = 0 }};
    if (try posix.poll(&fds, timeout_ms) == 0) return .none;
    var buf: [64]u8 = undefined;
    const len = posix.read(posix.STDIN_FILENO, &buf) catch return .closed;
    if (len == 0) return .closed;
    return eventOf(buf[0..len]);
}

fn readWindows(terminal: *const Terminal, timeout_ms: u31) Event {
    if (WaitForSingleObject(terminal.state, timeout_ms) != wait_object_0) return .none;
    var records: [1]InputRecord = undefined;
    var count: u32 = 0;
    if (ReadConsoleInputW(terminal.state, &records, records.len, &count) == 0) return .closed;
    if (count == 0 or records[0].kind != key_event) return .none;
    const key = records[0].event.key;
    // Shift and the like come without a character.
    if (key.down == 0 or key.char == 0) return .none;
    return keyEvent(key.char);
}

/// Only a key by itself counts, held or not, no text with it inside, like a paste or what an arrow key sends.
fn eventOf(typed: []const u8) Event {
    if (!std.mem.allEqual(u8, typed, typed[0])) return .none;
    return keyEvent(typed[0]);
}

fn keyEvent(char: u16) Event {
    return switch (char) {
        'd' => .detach,
        'p' => .pause,
        'P' => .pause_queue,
        'c' => .cancel,
        'w' => .wait,
        std.ascii.control_code.esc => .escape,
        else => .none,
    };
}

// Also false when stdin isn't this process's terminal.
fn isInForeground() bool {
    // std has no `tcgetpgrp` for macOS, and Linux builds have no libc.
    if (builtin.os.tag != .linux) return tcgetpgrp(posix.STDIN_FILENO) == getpgrp();
    const group = posix.tcgetpgrp(posix.STDIN_FILENO) catch return false;
    return group == std.os.linux.getpgid(0);
}

test "a key does something, a paste or an arrow key doesn't" {
    try std.testing.expectEqual(.detach, eventOf("d"));
    try std.testing.expectEqual(.pause, eventOf("pp"));
    try std.testing.expectEqual(.pause_queue, eventOf("P"));
    try std.testing.expectEqual(.escape, eventOf("\x1b"));
    try std.testing.expectEqual(.none, eventOf("q"));
    try std.testing.expectEqual(.none, eventOf("cd dir"));
    try std.testing.expectEqual(.none, eventOf("\x1b[D"));
}
