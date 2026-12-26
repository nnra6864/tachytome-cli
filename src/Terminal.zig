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
pub const Event = union(enum) {
    none,
    typed: Typed,
    interrupt,
    closed,
    /// It was suspended, this isn't a key.
    @"resume",
};

/// What came in at once: a key, held or not, a paste, or what a key like an arrow sends.
pub const Typed = struct {
    buffer: [64]u8,
    length: usize,

    pub fn of(bytes: []const u8) Typed {
        var typed: Typed = .{ .buffer = undefined, .length = bytes.len };
        @memcpy(typed.buffer[0..bytes.len], bytes);
        return typed;
    }

    pub fn text(typed: *const Typed) []const u8 {
        return typed.buffer[0..typed.length];
    }

    /// The key when it has a name, null for any other. A key that is held can come in several times at once.
    pub fn special(typed: *const Typed) ?Special {
        const all = [_]struct { []const u8, Special.Key }{
            .{ "\x1b[A", .up },   .{ "\x1bOA", .up },
            .{ "\x1b[B", .down }, .{ "\x1bOB", .down },
            .{ "\r", .enter },    .{ "\n", .enter },
            .{ "\t", .enter },
        };
        for (all) |known| {
            var rest = typed.text();
            var times: usize = 0;
            while (std.mem.cutPrefix(u8, rest, known[0])) |after| : (times += 1) rest = after;
            if (times > 0 and rest.len == 0) return .{ .key = known[1], .times = times };
        }
        return null;
    }

    /// The key when it is one by itself, null for text with it inside.
    pub fn key(typed: *const Typed) ?u8 {
        if (typed.length == 0 or !std.mem.allEqual(u8, typed.text(), typed.buffer[0])) return null;
        return typed.buffer[0];
    }
};

/// Tab does what Enter does, it toggles in Tachytome's lists.
pub const Special = struct {
    key: Key,
    times: usize,

    pub const Key = enum { up, down, enter };
};

/// How much fits.
pub const Size = struct { rows: usize, columns: usize };

/// For a terminal that doesn't say.
const default_size: Size = .{ .rows = 24, .columns = 80 };

const State = if (is_windows) windows.HANDLE else posix.termios;

/// The keyboard on Windows, the terminal's own mode elsewhere.
state: State,

extern "c" fn getpgrp() c_int;
extern "c" fn tcgetpgrp(fd: c_int) c_int;
extern "kernel32" fn WaitForSingleObject(handle: windows.HANDLE, milliseconds: u32) callconv(.winapi) u32;
extern "kernel32" fn ReadConsoleInputW(input: windows.HANDLE, records: [*]InputRecord, length: u32, read: *u32) callconv(.winapi) c_int;

const wait_object_0 = 0;
const key_event = 1;
const up_key_code = 0x26;
const down_key_code = 0x28;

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
    // Ctrl+Z would leave the shell inside the panel.
    mode.cc[@backingInt(posix.V.SUSP)] = if (builtin.os.tag == .linux) 0 else 0xff;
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
    var typed: Typed = .of("");
    typed.length = posix.read(posix.STDIN_FILENO, &typed.buffer) catch return .closed;
    if (typed.length == 0) return .closed;
    return .{ .typed = typed };
}

fn readWindows(terminal: *const Terminal, timeout_ms: u31) Event {
    if (WaitForSingleObject(terminal.state, timeout_ms) != wait_object_0) return .none;
    var records: [1]InputRecord = undefined;
    var count: u32 = 0;
    if (ReadConsoleInputW(terminal.state, &records, records.len, &count) == 0) return .closed;
    if (count == 0 or records[0].kind != key_event) return .none;
    const key = records[0].event.key;
    if (key.down == 0) return .none;
    // Shift and the like come without a character, arrows too.
    if (key.char == 0) return switch (key.key_code) {
        up_key_code => .{ .typed = .of("\x1b[A") },
        down_key_code => .{ .typed = .of("\x1b[B") },
        else => .none,
    };
    return .{ .typed = .of(&.{std.math.cast(u8, key.char) orelse return .none}) };
}

/// The size it has now.
pub fn size(io: Io) Size {
    const found = askSize(io) catch return default_size;
    return if (found.rows == 0 or found.columns == 0) default_size else found;
}

fn askSize(io: Io) !Size {
    if (is_windows) {
        var info = windows.CONSOLE.USER_IO.GET_SCREEN_BUFFER_INFO;
        if (try info.operate(io, .stdout()) != .SUCCESS) return default_size;
        return .{ .rows = @intCast(info.Data.dwWindowSize.Y), .columns = @intCast(info.Data.dwWindowSize.X) };
    }
    var winsize: posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
    const result = (try io.operate(.{ .device_io_control = .{ .file = .stdout(), .code = posix.T.IOCGWINSZ, .arg = &winsize } })).device_io_control;
    return if (result < 0) default_size else .{ .rows = winsize.row, .columns = winsize.col };
}

// Also false when stdin isn't this process's terminal.
fn isInForeground() bool {
    // std has no `tcgetpgrp` for macOS, and Linux builds have no libc.
    if (builtin.os.tag != .linux) return tcgetpgrp(posix.STDIN_FILENO) == getpgrp();
    const group = posix.tcgetpgrp(posix.STDIN_FILENO) catch return false;
    return group == std.os.linux.getpgid(0);
}

test "arrows, Enter and Tab are special keys" {
    try std.testing.expectEqual(Special{ .key = .up, .times = 1 }, Typed.of("\x1b[A").special());
    try std.testing.expectEqual(Special{ .key = .down, .times = 2 }, Typed.of("\x1bOB\x1bOB").special());
    try std.testing.expectEqual(.enter, Typed.of("\r").special().?.key);
    try std.testing.expectEqual(.enter, Typed.of("\t").special().?.key);
    try std.testing.expectEqual(null, Typed.of("").special());
    try std.testing.expectEqual(null, Typed.of("\x1b").special());
    try std.testing.expectEqual(null, Typed.of("a\n").special());
}

test "a key by itself is one, a paste or an arrow key isn't" {
    try std.testing.expectEqual('d', Typed.of("d").key());
    try std.testing.expectEqual('p', Typed.of("pp").key());
    try std.testing.expectEqual(std.ascii.control_code.esc, Typed.of("\x1b").key());
    try std.testing.expectEqual(null, Typed.of("cd dir").key());
    try std.testing.expectEqual(null, Typed.of("\x1b[D").key());
}
