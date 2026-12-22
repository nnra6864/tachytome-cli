//! Follows `daemon.log` while another process writes it, also over its rotation.

const std = @import("std");
const constants = @import("constants.zig");
const log = @import("log.zig");

const LogTail = @This();
const Io = std.Io;

/// How much of the end of the log `rewind` looks at, enough for the lines `tachytome` shows.
const rewind_max_bytes = constants.attach_lines * log.line_max;
const chunk_bytes = 4096;

/// The log that was read last, null while there was none.
inode: ?Io.File.INode = null,
pos: u64 = 0,

/// Follows what is written from now on. A log that doesn't exist yet is read from its start.
pub fn init(io: Io, dir: Io.Dir) !LogTail {
    const stat = dir.statFile(io, constants.log_name, .{}) catch |e| switch (e) {
        error.FileNotFound => return .{},
        else => return e,
    };
    return .{ .inode = stat.inode, .pos = stat.size };
}

/// Goes back to the start of the last `lines` lines.
pub fn rewind(tail: *LogTail, io: Io, dir: Io.Dir, lines: usize) !void {
    if (tail.pos == 0) return;
    const file = try dir.openFile(io, constants.log_name, .{});
    defer file.close(io);
    var buf: [rewind_max_bytes]u8 = undefined;
    const from = tail.pos -| buf.len;
    const text = buf[0..try file.readPositionalAll(io, buf[0..@intCast(tail.pos - from)], from)];
    var start = text.len;
    var left = lines;
    while (left > 0 and start > 0) : (left -= 1) {
        start = if (std.mem.findScalarLast(u8, text[0 .. start - 1], '\n')) |i| i + 1 else 0;
    }
    tail.pos = from + start;
}

/// Writes the whole lines added since the last call.
pub fn poll(tail: *LogTail, io: Io, dir: Io.Dir, writer: *Io.Writer) !void {
    const stat = dir.statFile(io, constants.log_name, .{}) catch |e| switch (e) {
        error.FileNotFound => return,
        else => return e,
    };
    if (tail.inode != stat.inode) {
        if (tail.inode != null) try tail.copy(io, dir, constants.log_old_name, writer);
        tail.inode = stat.inode;
        tail.pos = 0;
    }
    if (stat.size > tail.pos) try tail.copy(io, dir, constants.log_name, writer);
}

fn copy(tail: *LogTail, io: Io, dir: Io.Dir, name: []const u8, writer: *Io.Writer) !void {
    const file = dir.openFile(io, name, .{}) catch |e| switch (e) {
        error.FileNotFound => return,
        else => return e,
    };
    defer file.close(io);
    // It may have been rotated since it was looked at, the next poll finds it under the other name.
    if ((try file.stat(io)).inode != tail.inode) return;
    var buf: [chunk_bytes]u8 = undefined;
    while (true) {
        const text = buf[0..try file.readPositionalAll(io, &buf, tail.pos)];
        const end = if (std.mem.findScalarLast(u8, text, '\n')) |i| i + 1 else if (text.len == buf.len) text.len else 0;
        if (end == 0) return;
        for (text[0..end]) |*byte| if (isControl(byte.*)) {
            byte.* = '?';
        };
        try writer.writeAll(text[0..end]);
        tail.pos += end;
    }
}

// Names of other machines are in the log, one must not reach the terminal as an escape sequence.
fn isControl(byte: u8) bool {
    return std.ascii.isControl(byte) and byte != '\n' and byte != '\t';
}

fn expectPoll(tail: *LogTail, dir: Io.Dir, expected: []const u8) !void {
    var buf: [chunk_bytes * 3]u8 = undefined;
    var writer: Io.Writer = .fixed(&buf);
    try tail.poll(std.testing.io, dir, &writer);
    try std.testing.expectEqualStrings(expected, writer.buffered());
}

fn append(dir: Io.Dir, text: []const u8) !void {
    const io = std.testing.io;
    const file = try dir.createFile(io, constants.log_name, .{ .truncate = false });
    defer file.close(io);
    try file.writePositionalAll(io, text, try file.length(io));
}

test "only new whole lines are followed, and a log that starts later is read whole" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var early = try init(io, tmp.dir);
    try expectPoll(&early, tmp.dir, "");
    try append(tmp.dir, "a\n");
    var late = try init(io, tmp.dir);
    try expectPoll(&early, tmp.dir, "a\n");
    try expectPoll(&late, tmp.dir, "");
    try append(tmp.dir, "b\nhal");
    try expectPoll(&late, tmp.dir, "b\n");
    try append(tmp.dir, "f\n");
    try expectPoll(&late, tmp.dir, "half\n");
}

test "a rotation loses no line" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try append(tmp.dir, "a\n");
    var tail = try init(io, tmp.dir);
    try append(tmp.dir, "last\n");
    try tmp.dir.rename(constants.log_name, tmp.dir, constants.log_old_name, io);
    try append(tmp.dir, "first\n");
    try expectPoll(&tail, tmp.dir, "last\nfirst\n");
    try expectPoll(&tail, tmp.dir, "");
}

test "rewind goes back whole lines, at most to the start" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try append(tmp.dir, "a\nb\nc\n");
    var tail = try init(io, tmp.dir);
    try tail.rewind(io, tmp.dir, 2);
    try expectPoll(&tail, tmp.dir, "b\nc\n");
    try tail.rewind(io, tmp.dir, 9);
    try expectPoll(&tail, tmp.dir, "a\nb\nc\n");
}

test "more than a chunk is followed in one go, without escape sequences" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var tail = try init(io, tmp.dir);
    var lines: [6 * 1000]u8 = @splat('x');
    for (0..6) |i| lines[i * 1000 + 999] = '\n';
    try append(tmp.dir, lines ++ "\x1b[2J\n");
    try expectPoll(&tail, tmp.dir, lines ++ "?[2J\n");
}
