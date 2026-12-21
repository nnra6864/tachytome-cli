//! Reads ffmpeg's `-progress` output: `key=value` lines, each block ending with `progress=continue` or
//! `progress=end`. Keeps the last complete block as text, so Tachytome reads it like its own progress file.

const std = @import("std");
const constants = @import("constants.zig");

const Progress = @This();

const end_key = "progress=";
const line_max = 1024;

line: [line_max]u8 = undefined,
line_len: usize = 0,
current: [constants.progress_block_max_bytes]u8 = undefined,
current_len: usize = 0,
overflow: bool = false,
last: [constants.progress_block_max_bytes]u8 = undefined,
last_len: usize = 0,
complete: bool = false,

/// Takes the next bytes of ffmpeg's stdout, in pieces of any size. True when a block was completed.
pub fn feed(p: *Progress, bytes: []const u8) bool {
    var fresh = false;
    var rest = bytes;
    while (rest.len > 0) {
        const newline = std.mem.findScalar(u8, rest, '\n');
        const piece = if (newline) |i| rest[0 .. i + 1] else rest;
        p.appendLine(piece);
        rest = rest[piece.len..];
        if (newline != null and p.endLine()) fresh = true;
    }
    return fresh;
}

/// The last complete block, null before the first one.
pub fn block(p: *const Progress) ?[]const u8 {
    return if (p.complete) p.last[0..p.last_len] else null;
}

// A line longer than `line_max` is cut, only its start decides whether it ends a block.
fn appendLine(p: *Progress, piece: []const u8) void {
    const room = line_max - p.line_len;
    const n = @min(room, piece.len);
    @memcpy(p.line[p.line_len..][0..n], piece[0..n]);
    p.line_len += n;
    if (n < piece.len) p.overflow = true;
}

fn endLine(p: *Progress) bool {
    const line = p.line[0..p.line_len];
    p.line_len = 0;
    if (!p.overflow and p.current_len + line.len <= p.current.len) {
        @memcpy(p.current[p.current_len..][0..line.len], line);
        p.current_len += line.len;
    } else {
        p.overflow = true;
    }
    if (!std.mem.startsWith(u8, line, end_key)) return false;
    const publish = !p.overflow;
    if (publish) {
        @memcpy(p.last[0..p.current_len], p.current[0..p.current_len]);
        p.last_len = p.current_len;
        p.complete = true;
    }
    p.current_len = 0;
    p.overflow = false;
    return publish;
}

const first_block = "frame=10\nfps=0.00\nout_time_us=400000\nspeed=1.2x\nprogress=continue\n";
const second_block = "frame=75\nfps=25.0\nout_time_us=3000000\nspeed=1x\nprogress=end\n";

test "a block counts only once its progress line is complete" {
    var p: Progress = .{};
    try std.testing.expect(!p.feed("frame=10\nfps=0.00\n"));
    try std.testing.expectEqual(@as(?[]const u8, null), p.block());
    try std.testing.expect(!p.feed("out_time_us=400000\nspeed=1.2x\nprogress=cont"));
    try std.testing.expectEqual(@as(?[]const u8, null), p.block());
    try std.testing.expect(p.feed("inue\n"));
    try std.testing.expectEqualStrings(first_block, p.block().?);
}

test "the last block wins, also when a feed holds several, and progress=end ends one" {
    var p: Progress = .{};
    try std.testing.expect(p.feed(first_block ++ second_block ++ "frame=80\n"));
    try std.testing.expectEqualStrings(second_block, p.block().?);
}

test "bytes fed one at a time give the same block" {
    var p: Progress = .{};
    var fresh: usize = 0;
    for (first_block ++ second_block) |byte| {
        if (p.feed(&.{byte})) fresh += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), fresh);
    try std.testing.expectEqualStrings(second_block, p.block().?);
}

test "a block too large is dropped and the next one is read" {
    var p: Progress = .{};
    var big: [constants.progress_block_max_bytes]u8 = @splat('x');
    big[big.len - 1] = '\n';
    try std.testing.expect(!p.feed("frame=1\n"));
    try std.testing.expect(!p.feed(&big));
    try std.testing.expect(!p.feed("progress=continue\n"));
    try std.testing.expectEqual(@as(?[]const u8, null), p.block());
    try std.testing.expect(p.feed(first_block));
    try std.testing.expectEqualStrings(first_block, p.block().?);
}

test "a line too long for the line buffer drops its block" {
    var p: Progress = .{};
    const long: [line_max + 10]u8 = @splat('y');
    try std.testing.expect(!p.feed(&long));
    try std.testing.expect(!p.feed("\nprogress=continue\n"));
    try std.testing.expectEqual(@as(?[]const u8, null), p.block());
    try std.testing.expect(p.feed(second_block));
    try std.testing.expectEqualStrings(second_block, p.block().?);
}
