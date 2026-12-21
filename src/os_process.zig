//! Pausing, resuming and killing ffmpeg, and finding one that outlived the daemon. Signals on POSIX,
//! `NtSuspendProcess`/`NtResumeProcess` and `NtTerminateProcess` on Windows.

const std = @import("std");
const builtin = @import("builtin");
const constants = @import("constants.zig");
const log = @import("log.zig");

const Io = std.Io;
const Child = std.process.Child;
const windows = std.os.windows;
const is_windows = builtin.os.tag == .windows;

/// What can be done to a running ffmpeg.
pub const Action = enum { pause, @"resume", kill };

/// Linux keeps this many bytes of a program's name, `TASK_COMM_LEN` less its terminator.
const linux_comm_max = 15;
const exe_ext = ".exe";
const stat_max_bytes = 1024;
const path_max_bytes = 4096;
const windows_path_max = 32768;

const kill_exit_code = 1;
const process_terminate: u32 = 0x0001;
const process_query_limited_information: u32 = 0x1000;
const synchronize: u32 = 0x00100000;

extern "ntdll" fn NtSuspendProcess(process: windows.HANDLE) callconv(.winapi) windows.NTSTATUS;
extern "ntdll" fn NtResumeProcess(process: windows.HANDLE) callconv(.winapi) windows.NTSTATUS;
extern "kernel32" fn GetProcessId(process: windows.HANDLE) callconv(.winapi) u32;
extern "kernel32" fn OpenProcess(access: u32, inherit: i32, pid: u32) callconv(.winapi) ?windows.HANDLE;
extern "kernel32" fn QueryFullProcessImageNameW(process: windows.HANDLE, flags: u32, name: [*]u16, size: *u32) callconv(.winapi) i32;
extern "c" fn proc_pidpath(pid: c_int, buffer: [*]u8, size: u32) c_int;

/// The pid of a spawned child.
pub fn pidOf(child: *const Child) u32 {
    if (is_windows) return GetProcessId(child.id.?);
    return @intCast(child.id.?);
}

/// Pauses, resumes or kills a spawned child that was not waited for yet. Killing does not wait, and works on
/// a paused child too.
pub fn act(child: *const Child, action: Action) !void {
    if (is_windows) {
        const handle = child.id.?;
        const status = switch (action) {
            .pause => NtSuspendProcess(handle),
            .@"resume" => NtResumeProcess(handle),
            .kill => windows.ntdll.NtTerminateProcess(handle, @fromBackingInt(kill_exit_code)),
        };
        if (status != .SUCCESS) return error.Unexpected;
    } else {
        try std.posix.kill(child.id.?, switch (action) {
            .pause => .STOP,
            .@"resume" => .CONT,
            .kill => .KILL,
        });
    }
}

/// The name a program is known by: its file name, without `.exe` on Windows.
pub fn programName(path: []const u8) []const u8 {
    const base = baseName(path);
    if (is_windows and base.len > exe_ext.len and std.ascii.endsWithIgnoreCase(base, exe_ext)) return base[0 .. base.len - exe_ext.len];
    return base;
}

// Both separators on every OS, `args` may name a Windows path while running elsewhere in tests.
fn baseName(path: []const u8) []const u8 {
    const start = if (std.mem.findLastAny(u8, path, "/\\")) |i| i + 1 else 0;
    return path[start..];
}

/// True when the process `pid` still runs and its program has the name of `program`.
/// On Linux this is the name in `/proc/<pid>/stat`, a zombie does not count.
pub fn isRunning(io: Io, pid: u32, program: []const u8) bool {
    return switch (builtin.os.tag) {
        .linux => isRunningLinux(io, pid, program),
        .windows => isRunningWindows(pid, program),
        .macos => isRunningMacos(pid, program),
        else => false,
    };
}

/// Kills the process `pid`, which is not a child of this daemon, then waits up to `constants.orphan_kill_wait_ms`
/// for it to go away. Call only after `isRunning` said it is the program.
pub fn killOrphan(io: Io, pid: u32, program: []const u8) void {
    if (is_windows) {
        killOrphanWindows(pid);
    } else {
        killOrphanPosix(io, pid, program);
    }
}

fn killOrphanPosix(io: Io, pid: u32, program: []const u8) void {
    std.posix.kill(@intCast(pid), .KILL) catch |e| {
        log.warn("cannot kill {d}: {t}", .{ pid, e });
        return;
    };
    var waited: i64 = 0;
    while (isRunning(io, pid, program) and waited < constants.orphan_kill_wait_ms) : (waited += constants.orphan_check_ms) {
        io.sleep(.fromMilliseconds(constants.orphan_check_ms), .awake) catch return;
    }
}

/// The name and state letter in the text of `/proc/<pid>/stat`, "1234 (name) S ...".
pub fn parseStat(text: []const u8) ?struct { name: []const u8, state: u8 } {
    const open = std.mem.findScalar(u8, text, '(') orelse return null;
    const close = std.mem.findScalarLast(u8, text, ')') orelse return null;
    if (close < open or close + 2 >= text.len) return null;
    return .{ .name = text[open + 1 .. close], .state = text[close + 2] };
}

/// True when the name Linux shows for a process is that of `program`, cut like Linux cuts it.
pub fn sameLinuxName(shown: []const u8, program: []const u8) bool {
    const name = baseName(program);
    return std.mem.eql(u8, shown, name[0..@min(name.len, linux_comm_max)]);
}

fn isRunningLinux(io: Io, pid: u32, program: []const u8) bool {
    var path_buf: [32]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/proc/{d}/stat", .{pid}) catch return false;
    var buf: [stat_max_bytes]u8 = undefined;
    const text = Io.Dir.cwd().readFile(io, path, &buf) catch return false;
    const stat = parseStat(text) orelse return false;
    if (stat.state == 'Z' or stat.state == 'X') return false;
    return sameLinuxName(stat.name, program);
}

fn isRunningMacos(pid: u32, program: []const u8) bool {
    var buf: [path_max_bytes]u8 = undefined;
    const len = proc_pidpath(@intCast(pid), &buf, buf.len);
    if (len <= 0) return false;
    return std.mem.eql(u8, baseName(buf[0..@intCast(len)]), baseName(program));
}

fn isRunningWindows(pid: u32, program: []const u8) bool {
    const handle = OpenProcess(process_query_limited_information | synchronize, 0, pid) orelse return false;
    defer windows.CloseHandle(handle);
    const no_wait: windows.LARGE_INTEGER = 0;
    if (windows.ntdll.NtWaitForSingleObject(handle, .FALSE, &no_wait) != .TIMEOUT) return false;
    var wide: [windows_path_max]u16 = undefined;
    var len: u32 = wide.len;
    if (QueryFullProcessImageNameW(handle, 0, &wide, &len) == 0) return false;
    var utf8: [windows_path_max * 3]u8 = undefined;
    const n = std.unicode.utf16LeToUtf8(&utf8, wide[0..len]) catch return false;
    return std.ascii.eqlIgnoreCase(programName(utf8[0..n]), programName(program));
}

fn killOrphanWindows(pid: u32) void {
    const handle = OpenProcess(process_terminate | synchronize, 0, pid) orelse {
        log.warn("cannot open {d} to kill it", .{pid});
        return;
    };
    defer windows.CloseHandle(handle);
    _ = windows.ntdll.NtTerminateProcess(handle, @fromBackingInt(kill_exit_code));
    // NT timeouts are in 100 ns steps, negative for relative.
    const timeout: windows.LARGE_INTEGER = -constants.orphan_kill_wait_ms * 10_000;
    _ = windows.ntdll.NtWaitForSingleObject(handle, .FALSE, &timeout);
}

test "the stat line gives the name, also one with spaces and parentheses" {
    const plain = parseStat("1234 (ffmpeg) S 1 1234 1234 0 -1").?;
    try std.testing.expectEqualStrings("ffmpeg", plain.name);
    try std.testing.expectEqual(@as(u8, 'S'), plain.state);
    const odd = parseStat("99 (a (b) c) Z 1").?;
    try std.testing.expectEqualStrings("a (b) c", odd.name);
    try std.testing.expectEqual(@as(u8, 'Z'), odd.state);
    try std.testing.expect(parseStat("99 (x)") == null);
    try std.testing.expect(parseStat("garbage") == null);
}

test "Linux names compare by file name, cut at 15 bytes" {
    try std.testing.expect(sameLinuxName("ffmpeg", "/usr/bin/ffmpeg"));
    try std.testing.expect(sameLinuxName("ffmpeg", "ffmpeg"));
    try std.testing.expect(!sameLinuxName("ffprobe", "/usr/bin/ffmpeg"));
    try std.testing.expect(sameLinuxName("ffmpeg-with-a-l", "/opt/ffmpeg-with-a-long-name"));
    try std.testing.expect(!sameLinuxName("ffmpeg-with-a-long-name", "/opt/ffmpeg-with-a-long-name"));
}

test "a program's name is its file name" {
    try std.testing.expectEqualStrings("ffmpeg", programName("/usr/bin/ffmpeg"));
    try std.testing.expectEqualStrings("ffmpeg", programName("ffmpeg"));
    try std.testing.expectEqualStrings("", programName("/usr/bin/"));
}

test "this test process runs under its own name and a dead pid does not run" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    const pid: u32 = @intCast(std.os.linux.getpid());
    var buf: [path_max_bytes]u8 = undefined;
    const self = buf[0..try std.process.executablePath(io, &buf)];
    try std.testing.expect(isRunning(io, pid, self));
    try std.testing.expect(!isRunning(io, pid, "/usr/bin/not-this-one"));
    try std.testing.expect(!isRunning(io, std.math.maxInt(u32), self));
}
