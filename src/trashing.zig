//! Moves a file to the trash with the program Tachytome found for it.

const std = @import("std");
const builtin = @import("builtin");
const constants = @import("constants.zig");
const log = @import("log.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

/// `tool` of Tachytome for the trash of GNOME and others, every other one takes only the file.
const gio = "gio trash";

const macos_script = [_][]const u8{ "on run argv", "set f to POSIX file (item 1 of argv) as alias", "tell application \"Finder\" to delete f", "end run" };
const windows_script = "Add-Type -AssemblyName Microsoft.VisualBasic; [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile({s}, 'OnlyErrorDialogs', 'SendToRecycleBin')";

/// Trashes `path` and waits for it. False when that failed, the log says why.
pub fn trash(gpa: Allocator, io: Io, tool: []const u8, path: []const u8) bool {
    run(gpa, io, tool, path) catch |e| {
        log.warn("cannot trash {s}: {t}", .{ path, e });
        return false;
    };
    log.info("trashed {s}", .{path});
    return true;
}

fn run(gpa: Allocator, io: Io, tool: []const u8, path: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const result = try std.process.run(arena.allocator(), io, .{
        .argv = try command(arena.allocator(), builtin.os.tag, tool, path),
        .stdout_limit = .limited(constants.probe_output_max_bytes),
        .stderr_limit = .limited(constants.probe_output_max_bytes),
        .timeout = (Io.Timeout{ .duration = .{ .raw = .fromSeconds(constants.trash_timeout_s), .clock = .awake } }).toDeadline(io),
    });
    if (result.term.success()) return;
    log.warn("{s}: {s}", .{ tool, std.mem.trim(u8, result.stderr, " \r\n") });
    return error.CommandFailed;
}

fn command(arena: Allocator, os: std.Target.Os.Tag, tool: []const u8, path: []const u8) Allocator.Error![]const []const u8 {
    var args: std.ArrayList([]const u8) = .empty;
    switch (os) {
        .windows => try args.appendSlice(arena, &.{ "powershell", "-NoProfile", "-Command", try std.fmt.allocPrint(arena, windows_script, .{try quote(arena, path)}) }),
        .macos => {
            try args.append(arena, "osascript");
            for (macos_script) |line| try args.appendSlice(arena, &.{ "-e", line });
            try args.append(arena, path);
        },
        else => {
            try args.appendSlice(arena, if (std.mem.eql(u8, tool, gio)) &.{ "gio", "trash" } else &.{tool});
            try args.append(arena, path);
        },
    }
    return args.items;
}

/// A PowerShell string, which the curly quotes U+2018 to U+201B end too.
fn quote(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '\'');
    var i: usize = 0;
    while (i < text.len) {
        const is_curly = i + 3 <= text.len and text[i] == 0xe2 and text[i + 1] == 0x80 and text[i + 2] >= 0x98 and text[i + 2] <= 0x9b;
        const len: usize = if (is_curly) 3 else 1;
        if (is_curly or text[i] == '\'') try out.appendSlice(arena, text[i..][0..len]);
        try out.appendSlice(arena, text[i..][0..len]);
        i += len;
    }
    try out.append(arena, '\'');
    return out.items;
}

test "every system gets its own command, the path stays one argument" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = "/v/it's a.mkv";
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "gio", "trash", path }), try command(a, .linux, "gio trash", path));
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "trash-put", path }), try command(a, .linux, "trash-put", path));
    const mac = try command(a, .macos, "native", path);
    try std.testing.expectEqualStrings("osascript", mac[0]);
    try std.testing.expectEqualStrings(path, mac[mac.len - 1]);
    const windows = try command(a, .windows, "native", "C:\\it's \xe2\x80\x99.mkv");
    try std.testing.expect(std.mem.find(u8, windows[3], "DeleteFile('C:\\it''s \xe2\x80\x99\xe2\x80\x99.mkv', ") != null);
}

test "trashing runs the program and says whether it worked" {
    if (builtin.os.tag == .windows or builtin.os.tag == .macos) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a b", .data = "x" });
    const path = try tmp.dir.realPathFileAlloc(io, "a b", gpa);
    defer gpa.free(path);
    try std.testing.expect(!trash(gpa, io, "false", path));
    try std.testing.expect(!trash(gpa, io, "no-such-program", path));
    _ = try tmp.dir.statFile(io, "a b", .{});
    try std.testing.expect(trash(gpa, io, "rm", path));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "a b", .{}));
}
